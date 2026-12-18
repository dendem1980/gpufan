#!/usr/local/bin/perl
use strict;
use warnings;
use IO::Socket::INET;
use IO::Socket::UNIX;
use JSON::PP;
use Getopt::Long;
use Time::HiRes qw(time sleep);
use POSIX qw(strftime);

# ==============================================================================
#     
# ==============================================================================
my $CONFIG_FILE = '/usr/local/etc/gpufan.cfg';
my $VERSION     = '3.4.0-LATCH'; #  High-Temp Override  Coast-Down
$| = 1;   # autoflush stdout (daemon log)

#   
my %CFG         = ();
my $SOCKET      = undef;
my $LAST_TIME   = 0;
my $LAST_ERROR  = 0;
my $INTEGRAL    = 0;
my $STALL_BOOST = 0;
my $LAST_PACKET_TIME = 0;
my $SHUTDOWN_REQUESTED = 0;
my $CURRENT_FAN_PWM = 0; #    (coast-down)
my $HIGH_MODE = 0;   # 1 = forced 100% (latched)
my $HIGH_HOLD = 0;   # debounce counter for HIGH entry
my $prev_mode;       # last mode for transition logging
my $STATUS_SOCK      = undef;
my $START_TIME       = time();
my $CURRENT_MODE     = 'STARTING';
my $LAST_AGENT_STATUS = 'unknown';
my $LAST_TEMP        = undef;
my $LAST_POWER       = undef;
my $LAST_LOAD        = undef;
my $LAST_RPM         = 0;
my $LAST_RPM_VALID   = 0;
my $LAST_IDEAL_PWM   = 0;
my $LAST_ACTUAL_PWM  = 0;
my $LAST_UPDATE_TIME = 0;


#   VM
my $last_vm_check_time = 0;
my $cached_vm_running  = 1;

#  
my $debug_mode = 0;
my $verbose    = 0;
my $is_daemon  = 0;

# ==============================================================================
#  
# ==============================================================================
$SIG{TERM} = sub { 
    log_msg("INFO", "Received SIGTERM. Initiating graceful shutdown...");
    $SHUTDOWN_REQUESTED = 1; 
};
$SIG{INT}  = sub { 
    log_msg("INFO", "Received SIGINT. Initiating graceful shutdown...");
    $SHUTDOWN_REQUESTED = 1; 
};

# ==============================================================================
# MAIN ENTRY POINT
# ==============================================================================
GetOptions(
    'debug'   => \$debug_mode,
    'verbose' => \$verbose,
    'daemon'  => \$is_daemon,
) or die "Usage: $0 [--debug] [--verbose]\n";

init_and_run();
exit 0;

# ==============================================================================
# CORE DAEMON LOGIC
# ==============================================================================
sub init_and_run {
    load_config();
    validate_config();
    
    $SOCKET = IO::Socket::INET->new(
        LocalPort => $CFG{port},
        Proto     => 'udp'
    ) or die "CRITICAL: Failed to bind UDP port $CFG{port}: $!\n";
    
    $SOCKET->blocking(0);
    
    unlink $CFG{socket_path} if -e $CFG{socket_path};
    $STATUS_SOCK = IO::Socket::UNIX->new(
        Type   => SOCK_STREAM,
        Local  => $CFG{socket_path},
        Listen => 5,
    ) or die "CRITICAL: Failed to bind UNIX socket $CFG{socket_path}: $!\n";
    chmod 0660, $CFG{socket_path};
    $STATUS_SOCK->blocking(0);

    
    $LAST_TIME       = time();
    $LAST_ERROR      = 0;
    $INTEGRAL        = 0;
    $STALL_BOOST     = 0;
    $LAST_PACKET_TIME = time();
    $CURRENT_FAN_PWM = 0;
    
    log_info("SUCCESS: GPU Fan Controller v$VERSION started on UDP port $CFG{port}");
    main_loop();
}

sub load_config {
    open(my $fh, '<', $CONFIG_FILE) or die "CRITICAL: Cannot open config file ($CONFIG_FILE): $!\n";
    while (my $line = <$fh>) {
        chomp $line;
        $line =~ s/#.*$//;
        $line =~ s/^\s+|\s+$//g;
        next if $line eq '' || $line =~ /^\[/;
        next unless $line =~ /^([A-Za-z_][A-Za-z0-9_]*)\s*=\s*(.*?)\s*$/;
        my ($key, $val) = ($1, $2);
        $val =~ s/^"(.*)"$/$1/;
        $CFG{$key} = $val;
    }
    close($fh);
}

sub validate_config {
    sub _num {
        my ($key, $default, $min, $max) = @_;
        my $v = $CFG{$key};
        if (!defined $v || $v eq '') {
            return $default if defined $default;
            die "CRITICAL: Missing required config parameter: $key\n";
        }
        die "CRITICAL: $key must be numeric, got '$v'\n"
            unless $v =~ /^[+-]?(?:\d+(?:\.\d*)?|\.\d+)$/;
        my $num = 0 + $v;
        die "CRITICAL: $key out of range [$min..$max]: $v\n"
            if defined $min && ($num < $min || $num > $max);
        return $num;
    }
    
    sub _str {
        my ($key, $pattern) = @_;
        my $v = $CFG{$key};
        die "CRITICAL: Missing required config parameter: $key\n"
            unless defined $v && $v =~ /\S/;
        die "CRITICAL: Invalid value for $key: '$v'\n"
            unless $v =~ $pattern;
        return $v;
    }
    
    $CFG{port}             = _num('port',             undef, 1, 65535);
    $CFG{socket_path}      = $CFG{socket_path} // '/var/run/gpufan.sock';
    die "CRITICAL: Invalid socket_path: '$CFG{socket_path}'\n"
        unless $CFG{socket_path} =~ m{^/[A-Za-z0-9_./-]+$};

    $CFG{fail_percent}     = _num('fail_percent',     undef, 0, 100);
    $CFG{vm_stop_percent}  = _num('vm_stop_percent',  undef, 0, 100);
    $CFG{target_temp}      = _num('target_temp',      undef, 20, 110);
    $CFG{polling_interval} = _num('polling_interval', 1.0,   0.1, 10);
    $CFG{fan_name}         = _str('fan_name',         qr/^[A-Za-z0-9_.-]+$/);
    $CFG{sensor_path}      = _str('sensor_path',      qr#^/[A-Za-z0-9_./-]+$#);
    
    die "CRITICAL: sensor_path is not an executable file: $CFG{sensor_path}\n"
        unless -x $CFG{sensor_path};
    
    $CFG{vm_name}  = $CFG{name} // '';
    $CFG{check_vm} = (lc($CFG{check_vm}          // 'yes') eq 'yes') ? 1 : 0;
    $CFG{use_ff}   = (lc($CFG{use_feedforward}   // 'no')  eq 'yes') ? 1 : 0;
    $CFG{use_gs}   = (lc($CFG{use_gain_scheduling} // 'no') eq 'yes') ? 1 : 0;
    
    $CFG{zr_temp}   = _num('zero_rpm_temp_trigger', 30,   0, 120);
    $CFG{zr_pwr}    = _num('zero_rpm_pwr_trigger',  18,   0, 1000);
    $CFG{kp_static} = _num('kp_static', 1.0,  0, 100);
    $CFG{ki_static} = _num('ki_static', 0.1,  0, 100);
    $CFG{kd_static} = _num('kd_static', 0.05, 0, 100);
    
    $CFG{ff_thresh} = _num('threshold_watts', 50,  0, 1000);
    $CFG{ff_slope}  = _num('slope',           0.2, 0, 10);
    $CFG{ff_offset} = _num('offset',          0.0, 0, 100);
    
    #  :    ()
    $CFG{coast_time} = _num('coast_time', 20, 1, 60);
    # --- High-Temp / High-Power override ---
    $CFG{high_power_enter}   = _num('high_power_enter',   80,   0, 1000);
    $CFG{high_temp_enter}    = _num('high_temp_enter',    55,  20,  110);
    $CFG{high_temp_exit}     = _num('high_temp_exit',     53,  20,  110);
    $CFG{emergency_temp}     = _num('emergency_temp',     80,  20,  120);
    $CFG{high_enter_samples} = _num('high_enter_samples',  1,   1,   60);

    die "CRITICAL: high_temp_exit must be < high_temp_enter\n"
        unless $CFG{high_temp_exit} < $CFG{high_temp_enter};
    die "CRITICAL: emergency_temp must be > high_temp_enter\n"
        unless $CFG{emergency_temp} > $CFG{high_temp_enter};
    die "CRITICAL: target_temp must be < high_temp_enter (no smooth band)\n"
        unless $CFG{target_temp} < $CFG{high_temp_enter};
    
    if ($CFG{check_vm}) {
        die "CRITICAL: name is required when check_vm=YES\n"
            unless defined $CFG{vm_name} && $CFG{vm_name} =~ /\S/;
        die "CRITICAL: Invalid VM name: '$CFG{vm_name}'\n"
            unless $CFG{vm_name} =~ /^[A-Za-z0-9_.-]+$/;
    }
    
    my @schedule_points;
    for my $key (sort keys %CFG) {
        next unless $key =~ /^point_/;
        my $v = $CFG{$key};
        if ($v =~ /^\s*([\d.]+)\s*=\s*([\d.]+)\s*,\s*([\d.]+)\s*,\s*([\d.]+)\s*$/) {
            push @schedule_points, {
                pwr => 0 + $1, kp => 0 + $2, ki => 0 + $3, kd => 0 + $4,
            };
        } else {
            warn "WARNING: Malformed gain point '$key': '$v'. Skipping.\n";
        }
    }
    
    my %seen_pwr;
    for my $p (@schedule_points) {
        die "CRITICAL: Duplicate gain-scheduling power point: $p->{pwr}\n"
            if $seen_pwr{$p->{pwr}}++;
    }
    
    if ($CFG{use_gs} && !@schedule_points) {
        warn "WARNING: use_gain_scheduling=YES but no valid point_* defined; using static gains.\n";
    }
    
    @schedule_points = sort { $a->{pwr} <=> $b->{pwr} } @schedule_points;
    $CFG{_schedule_ref} = \@schedule_points;
}

# Run a shell command with timeout (seconds). Returns output or undef on timeout/error.
sub run_cmd_timed {
    my ($cmd, $timeout) = @_;
    $timeout = 5 if !defined $timeout || $timeout <= 0;
    my $out = '';
    my $ok = eval {
        local $SIG{ALRM} = sub { die "__timeout__\n" };
        alarm($timeout);
        $out = `$cmd`;
        alarm(0);
        1;
    };
    if (!$ok) {
        alarm(0);
        my $err = $@ // 'unknown error';
        chomp $err;
        log_msg('WARN', "Command timed out/failed (${timeout}s): $cmd ($err)") if $debug_mode || $verbose;
        return undef;
    }
    return $out;
}

sub is_num {
    my ($v) = @_;
    return 0 if !defined $v;
    return ($v =~ /^[+-]?(?:\d+(?:\.\d*)?|\.\d+)$/) ? 1 : 0;
}

sub get_current_gains {
    my $pwr = shift;
    my $sched_ref = $CFG{_schedule_ref};
    
    return ($CFG{kp_static}, $CFG{ki_static}, $CFG{kd_static})
        if !$CFG{use_gs} || !$sched_ref || @$sched_ref == 0;
    
    my @schedule = @$sched_ref;
    
    if ($pwr <= $schedule[0]->{pwr}) {
        return ($schedule[0]->{kp}, $schedule[0]->{ki}, $schedule[0]->{kd});
    }
    
    if ($pwr >= $schedule[-1]->{pwr}) {
        return ($schedule[-1]->{kp}, $schedule[-1]->{ki}, $schedule[-1]->{kd});
    }
    
    for (my $i = 0; $i < @schedule - 1; $i++) {
        my $p0 = $schedule[$i];
        my $p1 = $schedule[$i + 1];
        if ($pwr >= $p0->{pwr} && $pwr <= $p1->{pwr}) {
            my $range = $p1->{pwr} - $p0->{pwr};
            return ($p0->{kp}, $p0->{ki}, $p0->{kd}) if $range == 0;
            my $factor = ($pwr - $p0->{pwr}) / $range;
            my $kp = $p0->{kp} + $factor * ($p1->{kp} - $p0->{kp});
            my $ki = $p0->{ki} + $factor * ($p1->{ki} - $p0->{ki});
            my $kd = $p0->{kd} + $factor * ($p1->{kd} - $p0->{kd});
            return ($kp, $ki, $kd);
        }
    }
    
    return ($CFG{kp_static}, $CFG{ki_static}, $CFG{kd_static});
}

sub main_loop {
    while (!$SHUTDOWN_REQUESTED) {
        my $buffer;
        my $now = time();
        
        handle_status_clients();
        
        # 1. Check VM Status
        my $is_running = 1;
        if ($CFG{check_vm}) {
            if ($now - $last_vm_check_time > 5) {
                my $safe_vm_name = quotemeta($CFG{vm_name});
                my $cmd = qq{vm list | grep "$safe_vm_name"};
                my $vm_status = run_cmd_timed($cmd, 5);
                $cached_vm_running = (defined $vm_status && $vm_status =~ /Running/i) ? 1 : 0;
                $last_vm_check_time = $now;
            }
            $is_running = $cached_vm_running;
        }
        
        if (!$is_running) {
            if ($verbose || $debug_mode) {
                print "STATUS: VM $CFG{vm_name} is STOPPED. Forcing fan to $CFG{vm_stop_percent}%.\n";
            }
            set_fan_speed($CFG{vm_stop_percent});
            $INTEGRAL        = 0;
            $LAST_ERROR      = 0;
            $STALL_BOOST     = 0;
            $LAST_TIME       = $now;
            $LAST_PACKET_TIME = $now;
            $CURRENT_FAN_PWM = $CFG{vm_stop_percent};
            $CURRENT_MODE = 'VM_STOPPED';
            sleep($CFG{polling_interval});
            next;
        }
        
        # 2. Receive Data (drain socket, keep only the latest packet to avoid lag)
        my $got_packet = 0;
        my $_pkt;
        while ($SOCKET->recv($_pkt, 4096)) {
            $buffer = $_pkt;
            $got_packet = 1;
        }
        if ($got_packet) {
            eval {
                my $data = decode_json($buffer);
                
                my $agent_status = $data->{status} // 'unknown';
                $LAST_AGENT_STATUS = $agent_status;
                if ($agent_status ne 'ok') {
                    if ($verbose || $debug_mode) {
                        print "WARNING: Agent reported status '$agent_status'. Ignoring sensor data. Entering fail-safe.\n";
                    }
                    set_fan_speed($CFG{fail_percent});
                    $INTEGRAL    = 0;
                    $LAST_ERROR  = 0;
                    $STALL_BOOST = 0;
                    $LAST_TIME   = $now;
                    $LAST_PACKET_TIME = $now;
                    $CURRENT_FAN_PWM = $CFG{fail_percent};
                    $CURRENT_MODE    = 'FAILSAFE';
                    $LAST_TEMP       = undef;
                    $LAST_POWER      = undef;
                    $LAST_LOAD       = undef;
                    $LAST_RPM_VALID  = 0;
                    $LAST_IDEAL_PWM  = $CFG{fail_percent};

                    next;
                }
                
                die "Invalid JSON packet: missing temp\n" unless defined $data->{temp};
                die "Invalid JSON packet: missing power\n" unless defined $data->{power};
                
                my $temp  = $data->{temp};
                my $power = $data->{power};
                my $load  = $data->{load} // 0;

                # Validate readings: reject NaN/garbage/out-of-range to avoid
                # dangerous actions (e.g. stale 23C -> ZERO RPM while real temp is high).
                if (!is_num($temp) || !is_num($power) || !is_num($load)
                    || $temp < -20 || $temp > 125
                    || $power < 0  || $power > 2000
                    || $load < 0   || $load > 100) {
                    log_msg('WARN', sprintf('Invalid sensor reading (temp=%s power=%s load=%s). Fail-safe.',
                        defined $temp ? $temp : 'undef',
                        defined $power ? $power : 'undef',
                        defined $load ? $load : 'undef'));
                    set_fan_speed($CFG{fail_percent});
                    $INTEGRAL    = 0;
                    $LAST_ERROR  = 0;
                    $STALL_BOOST = 0;
                    $LAST_TIME   = $now;
                    $LAST_PACKET_TIME = $now;
                    $CURRENT_FAN_PWM = $CFG{fail_percent};
                    $CURRENT_MODE    = 'FAILSAFE';
                    $LAST_AGENT_STATUS = 'bad_data';
                    $LAST_RPM_VALID  = 0;
                    $LAST_IDEAL_PWM  = $CFG{fail_percent};
                    next;
                }
                $LAST_AGENT_STATUS = 'ok';
                $LAST_TEMP         = $temp;
                $LAST_POWER        = $power;
                $LAST_LOAD         = $load;
                $LAST_UPDATE_TIME  = $now;

                
                if ($debug_mode) {
                    print "DEBUG: gpu_temp=${temp}C, gpu_load=${load}%, gpu_pwr=${power}W\n";
                }
                
                my $dt = $now - $LAST_TIME;
                $dt = 0.1 if $dt <= 0;
                $dt = 1.0 if $dt > 1.0;
                
                my $sensors_raw = run_cmd_timed("$CFG{sensor_path} -proto 2>/dev/null", 5);
                my $current_rpm = 0;
                my $rpm_valid   = 0;
                if (defined $sensors_raw && $sensors_raw =~ /name:\s*"\Q$CFG{fan_name}\E".*?value:\s*(\d+)/s) {
                    $current_rpm = $1;
                    $rpm_valid   = 1;
                } elsif (!defined $sensors_raw) {
                    log_msg('WARN', 'Sensor read timed out; keeping last RPM/assuming invalid.');
                }
                $LAST_RPM       = $current_rpm;
                $LAST_RPM_VALID = $rpm_valid;

                
                # -----------------------------------------------------------------
                # ר   (IDEAL TARGET)
                # -----------------------------------------------------------------
                my $error = $temp - $CFG{target_temp};
                my $ideal_target = 0;
                my $pid_output   = 0;
                my $ff_output    = 0;
                
                # 1. HIGH override: (P >= P_ENTER && T >= T_ENTER) -> 100%,
                #    latch until T_EXIT, regardless of power
                my $T_ENTER = $CFG{high_temp_enter};
                my $T_EXIT  = $CFG{high_temp_exit};
                my $P_ENTER = $CFG{high_power_enter};

                if ($HIGH_MODE) {
                    # Exit HIGH only when temp has cooled below exit AND power is no longer high.
                    # This prevents oscillation when sensor lags but power remains high.
                    if ($temp <= $T_EXIT && $power < $P_ENTER) {
                        $HIGH_MODE = 0;
                        $HIGH_HOLD = 0;
                    }
                }
                elsif (($temp >= $T_ENTER && $power >= $P_ENTER) || ($power >= $P_ENTER)) {
                    # High power alone triggers 100% (temp sensor may lag behind real GPU temp).
                    $HIGH_HOLD = $HIGH_HOLD + 1;
                    $HIGH_MODE = 1 if $HIGH_HOLD >= $CFG{high_enter_samples};
                }
                else {
                    $HIGH_HOLD = 0;
                }
                if ($temp >= $CFG{emergency_temp}) {
                    $HIGH_MODE = 1;
                    $HIGH_HOLD = 0;
                }

                if ($HIGH_MODE) {
                    $ideal_target = 100;
                    $INTEGRAL     = 0;
                    $LAST_ERROR   = 0;
                    $STALL_BOOST  = 0;
                }
                # 2. ZERO RPM
                elsif ($temp < $CFG{zr_temp} && $power < $CFG{zr_pwr}) {
                    $ideal_target = 0;
                    $INTEGRAL    = 0;
                    $STALL_BOOST = 0;
                    $LAST_ERROR   = 0;
                }
                # 3.   (PID + FF)
                else {
                    my ($kp, $ki, $kd) = get_current_gains($power);
                    
                    $INTEGRAL += $error * $dt;
                    $INTEGRAL = 50  if $INTEGRAL > 50;
                    $INTEGRAL = -50 if $INTEGRAL < -50;
                    
                    my $derivative = ($error - $LAST_ERROR) / $dt;
                    $pid_output = ($kp * $error) + ($ki * $INTEGRAL) + ($kd * $derivative);
                    
                    if ($CFG{use_ff} && $power > $CFG{ff_thresh}) {
                        $ff_output = $CFG{ff_slope} * ($power - $CFG{ff_thresh}) + $CFG{ff_offset};
                        $ff_output = 0 if $ff_output < 0;
                    }
                    
                    my $total_output = $pid_output + $ff_output;
                    $total_output = 100 if $total_output > 100;
                    $total_output = 20  if $total_output < 20;
                    $ideal_target = int($total_output);
                }
                
                # -----------------------------------------------------------------
                #    (ANTI-STALL)
                # -----------------------------------------------------------------
                if ($ideal_target >= 20 && $rpm_valid && $current_rpm == 0) {
                    $STALL_BOOST += 5;
                    $STALL_BOOST = 25 if $STALL_BOOST > 25;
                }
                elsif ($rpm_valid && $current_rpm > 100) {
                    $STALL_BOOST = 0;
                }
                $ideal_target += $STALL_BOOST;
                $ideal_target = 100 if $ideal_target > 100;
                
                # -----------------------------------------------------------------
                #   (COAST-DOWN)
                # -----------------------------------------------------------------
                my $actual_target = $ideal_target;
                if ($ideal_target < $CURRENT_FAN_PWM) {
                    my $total_drop = $CURRENT_FAN_PWM - $ideal_target;
                    my $steps      = $CFG{coast_time} / $CFG{polling_interval};
                    my $step_size  = $total_drop / $steps;
                    $actual_target = $CURRENT_FAN_PWM - $step_size;
                    if ($actual_target < $ideal_target) {
                        $actual_target = $ideal_target;
                    }
                }
                $CURRENT_FAN_PWM = $actual_target;
                $LAST_IDEAL_PWM  = $ideal_target;
                $LAST_ACTUAL_PWM = $actual_target;

                
                # -----------------------------------------------------------------
                #    
                # -----------------------------------------------------------------
                if ($verbose || $debug_mode) {
                    printf(
                        "VERBOSE: Temp=%dC, Power=%dW, RPM=%d, Ideal=%d%%, Actual=%d%% [PID: %d%%, FF: %d%%, Boost: +%d%%] | State: %s\n",
                        $temp, $power, $current_rpm, $ideal_target, $actual_target,
                        int($pid_output), int($ff_output), $STALL_BOOST,
                        ($actual_target == 0
                            ? "ZERO_RPM"
                            : ($STALL_BOOST > 0 ? "STALL_RECOVERY" : "RUNNING"))
                    );
                }
                
                my $mode = $HIGH_MODE ? 'HIGH' : ($ideal_target == 0 ? 'ZERO' : 'SMOOTH');
                $CURRENT_MODE = $mode;
                if (!defined $prev_mode || $prev_mode ne $mode) {
                    log_msg('INFO', sprintf('mode %s -> %s (T=%dC P=%dW RPM=%d)',
                        defined $prev_mode ? $prev_mode : '-', $mode, $temp, $power, $current_rpm));
                    $prev_mode = $mode;
                }
                set_fan_speed($actual_target);
                
                $LAST_ERROR       = $error;
                $LAST_TIME        = $now;
                $LAST_PACKET_TIME = $now;
            };
            if ($@) {
                warn "ERROR in controller loop: $@\n" if $debug_mode || $verbose;
                $INTEGRAL    = 0;
                $LAST_ERROR  = 0;
                $STALL_BOOST = 0;
            }
        }
        else {
            if ($now - $LAST_PACKET_TIME > 10) {
                if ($verbose || $debug_mode) {
                    print "WARN: Packet timeout (>10s). Entering fail-safe at $CFG{fail_percent}%\n";
                }
                $INTEGRAL    = 0;
                $LAST_ERROR  = 0;
                $STALL_BOOST = 0;
                $LAST_TIME   = $now;
                $CURRENT_MODE   = 'FAILSAFE';
                $LAST_RPM_VALID = 0;
                $LAST_IDEAL_PWM = $CFG{fail_percent};

                set_fan_speed($CFG{fail_percent});
                $CURRENT_FAN_PWM = $CFG{fail_percent};
            }
        }
        
        sleep($CFG{polling_interval});
    }
    
    close($STATUS_SOCK) if $STATUS_SOCK;
    unlink $CFG{socket_path} if defined $CFG{socket_path} && -e $CFG{socket_path};

    log_info("Setting fan to safe speed before exit.");
    set_fan_speed($CFG{fail_percent});
    exit(0);
}

# ------------------------------------------------------------------------------
# Read-only status interface (UNIX socket)
# ------------------------------------------------------------------------------
sub handle_status_clients {
    return unless $STATUS_SOCK;
    my $served = 0;
    while ($served < 8) {
        my $client = $STATUS_SOCK->accept;
        last unless $client;
        $served++;
        eval {
            $client->blocking(0);
            my $rin = '';
            vec($rin, fileno($client), 1) = 1;
            my $rout = $rin;
            if (select($rout, undef, undef, 0.05) > 0) {
                my $buf = '';
                sysread($client, $buf, 1024);
            }
            my $resp = build_status_json();
            syswrite($client, $resp . "\n");
        };
        close($client);
    }
}

sub build_status_json {
    my $now = time();
    my $age = ($LAST_PACKET_TIME && $LAST_PACKET_TIME > 0)
        ? $now - $LAST_PACKET_TIME : undef;
    my $stale = (defined $age && $age > 10) ? 1 : 0;
    my %st = (
        ok         => JSON::PP::true(),
        version    => $VERSION,
        pid        => $$,
        uptime_sec => int($now - $START_TIME),
        mode       => $CURRENT_MODE // 'STARTING',
        fail_safe  => ($CURRENT_MODE && $CURRENT_MODE eq 'FAILSAFE')
                        ? JSON::PP::true() : JSON::PP::false(),
        stale      => $stale ? JSON::PP::true() : JSON::PP::false(),
        agent      => {
            status   => $LAST_AGENT_STATUS // 'unknown',
            age_sec  => defined $age ? (sprintf('%.1f', $age) + 0) : undef,
            temp_c   => defined $LAST_TEMP  ? 0 + $LAST_TEMP  : undef,
            power_w  => defined $LAST_POWER ? 0 + $LAST_POWER : undef,
            load_pct => defined $LAST_LOAD  ? 0 + $LAST_LOAD  : undef,
        },
        fan        => {
            pwm_percent   => defined $CURRENT_FAN_PWM
                                ? int($CURRENT_FAN_PWM + 0.5) : 0,
            ideal_percent => defined $LAST_IDEAL_PWM
                                ? int($LAST_IDEAL_PWM + 0.5) : 0,
            rpm           => $LAST_RPM_VALID ? 0 + $LAST_RPM : undef,
        },
        config     => {
            target_temp     => 0 + $CFG{target_temp},
            fail_percent    => 0 + $CFG{fail_percent},
            high_temp_enter => 0 + $CFG{high_temp_enter},
            emergency_temp  => 0 + $CFG{emergency_temp},
        },
    );
    return JSON::PP->new->canonical->encode(\%st);
}

sub set_fan_speed {
    my $percent = shift;
    $percent = 0   unless defined $percent;
    $percent = int($percent);
    $percent = 0   if $percent < 0;
    $percent = 100 if $percent > 100;
    
    my $safe_sensor_path = quotemeta($CFG{sensor_path});
    my $safe_fan_name    = quotemeta($CFG{fan_name});
    
    my $cmd = sprintf(
        '%s -request="fan_control { name: \"%s\" nuvoton { manual_change_percent { percent: %d } } }" > /dev/null 2>&1',
        $safe_sensor_path,
        $safe_fan_name,
        $percent
    );
    
    my $rc = undef;
    my $ok = eval {
        local $SIG{ALRM} = sub { die "__timeout__\n" };
        alarm(5);
        $rc = system($cmd);
        alarm(0);
        1;
    };
    if (!$ok) {
        alarm(0);
        log_msg('WARN', 'Fan control command timed out (5s)');
        return;
    }
    if ($rc != 0 && ($debug_mode || $verbose)) {
        warn "WARNING: Fan control command failed rc=$rc\n";
    }
}

sub log_info {
    my ($msg) = @_;
    my $ts = strftime("%Y-%m-%d %H:%M:%S", localtime);
    print "[$ts] INFO: $msg\n";
}

sub log_msg {
    my ($level, $msg) = @_;
    my $ts = strftime("%Y-%m-%d %H:%M:%S", localtime);
    print "[$ts] [$level] $msg\n";
}
