#!/usr/local/bin/perl
# gpuagent.pl - read AMD GPU sensors via libdrm_amdgpu (FFI) and send
# a JSON sample to gpufan over UDP.
#
# Options are compatible with the old C agent:
#   -d /dev/dri/card0   -h 127.0.0.1   -p 9999   -i 1000
#
# If the GPU cannot be opened or its sensors cannot be read (for example,
# when the card is passed through to a VM), the agent stays silent and sends
# no UDP packets at all. Another agent (e.g. inside the VM) can feed gpufan
# in the meantime without this agent interfering.
use strict;
use warnings;
use Fcntl qw(O_RDWR);
use Getopt::Long;
use IO::Socket::INET;
use JSON::PP;
use POSIX qw(strftime);
use FFI::Platypus;
use FFI::Platypus::Buffer qw(scalar_to_buffer);

use constant {
    AMDGPU_INFO_SENSOR_GPU_TEMP      => 0x3,
    AMDGPU_INFO_SENSOR_GPU_LOAD      => 0x4,
    AMDGPU_INFO_SENSOR_GPU_AVG_POWER => 0x5,
};

my $devpath  = '/dev/dri/card0';
my $dst      = '127.0.0.1';
my $port     = 9999;
my $interval = 1000;      # milliseconds
my $lib      = '/usr/local/lib/libdrm_amdgpu.so.1';
my $verbose  = 0;
my $help     = 0;

GetOptions(
    'd=s'       => \$devpath,
    'h=s'       => \$dst,
    'p=i'       => \$port,
    'i=i'       => \$interval,
    'lib=s'     => \$lib,
    'v|verbose' => \$verbose,
    'help'      => \$help,
) or usage(2);
usage(0) if $help;

die "invalid port: $port\n" unless $port >= 1 && $port <= 65535;
$interval = 100 if $interval < 100;

sub usage {
    my $rc = shift // 0;
    print <<"USAGE";
Usage: $0 [options]

  -d PATH      GPU device (default /dev/dri/card0)
  -h ADDR      destination address (default 127.0.0.1)
  -p PORT      destination UDP port (default 9999)
  -i MS        polling interval in milliseconds (default 1000, min 100)
  -lib PATH    libdrm_amdgpu shared library
  -v           verbose diagnostics to stderr
  --help       this help
USAGE
    exit $rc;
}

die "libdrm_amdgpu not found: $lib\n" unless -e $lib;

my $ffi = FFI::Platypus->new(api => 2, lib => $lib);
$ffi->attach(amdgpu_device_initialize   => ['int', 'opaque', 'opaque', 'opaque'] => 'int');
$ffi->attach(amdgpu_query_sensor_info   => ['opaque', 'uint32', 'uint32', 'opaque'] => 'int');
$ffi->attach(amdgpu_device_deinitialize => ['opaque'] => 'int');

my $json = JSON::PP->new->canonical;

my $udp = IO::Socket::INET->new(
    PeerAddr => $dst,
    PeerPort => $port,
    Proto    => 'udp',
) or die "socket $dst:$port: $!\n";

warn sprintf("[%s] gpuagent.pl started: dev=%s dst=%s:%d interval=%dms pid=%d\n",
    strftime('%Y-%m-%d %H:%M:%S', localtime), $devpath, $dst, $port, $interval, $$);

my $stop = 0;
$SIG{TERM} = $SIG{INT} = sub { $stop = 1; };

my $last_open_error = '';

sub sleep_frac {
    my $sec = shift;
    select(undef, undef, undef, $sec) if $sec > 0;
}

sub open_device {
    sysopen(my $fh, $devpath, O_RDWR) or do {
        $last_open_error = "open $devpath: $!";
        warn "$last_open_error\n" if $verbose;
        return undef;
    };
    my $fd = fileno($fh);

    my $maj_s = pack('L', 0);
    my $min_s = pack('L', 0);
    my $dev_s = pack('Q', 0);
    my ($majp) = scalar_to_buffer($maj_s);
    my ($minp) = scalar_to_buffer($min_s);
    my ($devp) = scalar_to_buffer($dev_s);

    my $rc = amdgpu_device_initialize($fd, $majp, $minp, $devp);
    if ($rc != 0) {
        $last_open_error = "amdgpu_device_initialize rc=$rc";
        warn "$last_open_error\n" if $verbose;
        close($fh);
        return undef;
    }

    my $major = unpack('L', $maj_s);
    my $minor = unpack('L', $min_s);
    my $dev   = unpack('Q', $dev_s);
    warn "amdgpu initialized $major.$minor\n" if $verbose;

    return {
        fh    => $fh,
        fd    => $fd,
        dev   => $dev,
        major => $major,
        minor => $minor,
    };
}

sub close_device {
    my ($d) = @_;
    return unless $d;
    amdgpu_device_deinitialize($d->{dev});
    close($d->{fh});
}

sub query_sensor {
    my ($dev, $type) = @_;
    my $val_s = pack('l', 0);
    my ($valp) = scalar_to_buffer($val_s);
    my $rc = amdgpu_query_sensor_info($dev, $type, 4, $valp);
    return ($rc, unpack('l', $val_s));
}

sub clamp {
    my ($v, $lo, $hi) = @_;
    $v = $lo if $v < $lo;
    $v = $hi if $v > $hi;
    return $v;
}

my $d = undef;
my $udp_active = 1;   # whether the previous read succeeded

while (!$stop) {
    if (!$d) {
        $d = open_device();
        if (!$d) {
            if ($udp_active) {
                warn sprintf("[%s] GPU unavailable (%s); suppressing UDP output\n",
                    strftime('%Y-%m-%d %H:%M:%S', localtime), $last_open_error);
                $udp_active = 0;
            }
            sleep_frac(2);
            next;
        }
    }

    my ($rt, $temp_mc) = query_sensor($d->{dev}, AMDGPU_INFO_SENSOR_GPU_TEMP);
    my ($rl, $load)    = query_sensor($d->{dev}, AMDGPU_INFO_SENSOR_GPU_LOAD);
    my ($rp, $power)   = query_sensor($d->{dev}, AMDGPU_INFO_SENSOR_GPU_AVG_POWER);

    my $buf;
    if ($rt == 0 && $temp_mc > 0) {
        if (!$udp_active) {
            warn sprintf("[%s] GPU sensors readable again; resuming UDP output\n",
                strftime('%Y-%m-%d %H:%M:%S', localtime));
            $udp_active = 1;
        }

        my $temp_c = clamp(int($temp_mc / 1000), 0, 150);
        $load  = 0 if $rl != 0;
        $power = 0 if $rp != 0;
        $load  = clamp($load, 0, 100);
        $power = clamp($power, 0, 1000000);

        $buf = $json->encode({
            status => 'ok',
            temp   => $temp_c,
            power  => int($power),
            load   => int($load),
        });
    } else {
        # Do not send {"status":"error"}: another agent (for example in a VM
        # with the GPU passed through) may be feeding gpufan right now.
        # Staying silent lets that agent work without interference.
        if ($udp_active) {
            warn sprintf("[%s] sensor read failed (temp rc=%d load rc=%d power rc=%d); suppressing UDP output\n",
                strftime('%Y-%m-%d %H:%M:%S', localtime), $rt, $rl, $rp);
            $udp_active = 0;
        }
        close_device($d);
        $d = undef;
        $buf = undef;
    }

    if (defined $buf) {
        if (!defined $udp->send($buf)) {
            warn "sendto $dst:$port: $!\n";
        } elsif ($verbose) {
            warn "sent: $buf\n";
        }
    }

    sleep_frac($interval / 1000);
}

close_device($d);
close($udp);
print STDERR "gpuagent stopped\n" if $verbose;
exit 0;
