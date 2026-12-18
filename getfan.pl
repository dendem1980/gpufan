#!/usr/local/bin/perl
# getfan.pl - read gpufan status from its local UNIX socket.
use strict;
use warnings;
use Getopt::Long;
use IO::Socket::UNIX;
use JSON::PP;
use POSIX qw(strftime);

my $SOCK_PATH = '/var/run/gpufan.sock';
my $json_mode = 0;
my $watch     = 0;
my $interval  = 1.0;
my $help      = 0;

GetOptions(
    'socket|s=s'   => \$SOCK_PATH,
    'json|j'       => \$json_mode,
    'watch|w'      => \$watch,
    'interval|i=f' => \$interval,
    'help|h'       => \$help,
) or usage(2);
usage(0) if $help;
$interval = 0.2 if $interval < 0.2;

sub usage {
    my $rc = shift // 0;
    my $out = <<'USAGE';
Usage: getfan.pl [options]

  -s, --socket PATH    gpufan UNIX socket (default /var/run/gpufan.sock)
  -j, --json           print raw JSON
  -w, --watch          refresh continuously
  -i, --interval SEC   refresh interval for --watch (default 1.0)
  -h, --help           this help
USAGE
    print $out;
    exit $rc;
}

sub sleep_frac {
    my $sec = shift;
    select(undef, undef, undef, $sec);
}

sub fetch_status {
    my $sock = IO::Socket::UNIX->new(
        Peer => $SOCK_PATH,
        Type => SOCK_STREAM,
    ) or die "cannot connect to $SOCK_PATH: $!\n";

    $sock->autoflush(1);
    print $sock "GET\n";

    my $line = <$sock>;
    close($sock);

    die "empty response from $SOCK_PATH\n" unless defined $line && $line =~ /\S/;
    my $data = eval { decode_json($line) };
    die "invalid JSON from daemon: $@" if $@;
    return $data;
}

sub fmt_uptime {
    my $s = int(shift // 0);
    $s = 0 if $s < 0;
    my $d = int($s / 86400);
    $s %= 86400;
    my $h = int($s / 3600);
    $s %= 3600;
    my $m = int($s / 60);
    my $sec = $s % 60;
    return $d > 0
        ? sprintf('%dd %02dh %02dm %02ds', $d, $h, $m, $sec)
        : sprintf('%02dh %02dm %02ds', $h, $m, $sec);
}

sub fmt_val {
    my ($v, $suffix, $fmt) = @_;
    return 'n/a' unless defined $v;
    return sprintf($fmt // '%.1f', $v) . ($suffix // '');
}

sub render {
    my $d = shift;
    my $a = $d->{agent}  || {};
    my $f = $d->{fan}    || {};
    my $c = $d->{config} || {};

    my $mode = $d->{mode} // '?';
    my $temp = fmt_val($a->{temp_c},  ' C', '%.1f');
    my $power = fmt_val($a->{power_w}, ' W', '%.0f');
    my $load = fmt_val($a->{load_pct}, ' %', '%.0f');
    my $age = fmt_val($a->{age_sec},  's',  '%.1f');
    my $rpm = fmt_val($f->{rpm},     ' RPM', '%.0f');

    my $out = '';
    $out .= sprintf("gpufan %s  pid %s  uptime %s  mode %s\n",
        $d->{version} // '?', $d->{pid} // '?',
        fmt_uptime($d->{uptime_sec}), $mode);

    $out .= sprintf("GPU   temp %-8s power %-7s load %-6s agent %-8s last %s\n",
        $temp, $power, $load, $a->{status} // 'unknown', $age);

    $out .= sprintf("FAN   pwm %d%% (ideal %d%%)  speed %s\n",
        $f->{pwm_percent} // 0, $f->{ideal_percent} // 0, $rpm);

    $out .= sprintf("CTRL  target %d C  fail-safe %d%%  HIGH >= %d C  emergency %d C\n",
        $c->{target_temp} // 0, $c->{fail_percent} // 0,
        $c->{high_temp_enter} // 0, $c->{emergency_temp} // 0);

    my @warn;
    push @warn, 'FAIL-SAFE' if $d->{fail_safe};
    push @warn, 'STALE DATA (>10s)' if $d->{stale};
    push @warn, "agent status $a->{status}" if ($a->{status} // '') ne 'ok';
    if (defined $a->{temp_c} && defined $c->{emergency_temp}
        && $a->{temp_c} >= $c->{emergency_temp}) {
        push @warn, 'EMERGENCY TEMPERATURE';
    }
    $out .= "WARN  " . join('; ', @warn) . "\n" if @warn;

    return $out;
}

my $encode = JSON::PP->new->canonical;

while (1) {
    if ($watch && !$json_mode && -t STDOUT) {
        print "\e[H\e[2J";
    }

    my $data = eval { fetch_status() };
    if (!$data) {
        my $err = $@ || "unknown error\n";
        print STDERR "getfan: $err";
        exit 1 unless $watch;
        sleep_frac($interval);
        next;
    }

    if ($json_mode) {
        print $encode->encode($data), "\n";
    } else {
        print render($data);
    }

    last unless $watch;
    sleep_frac($interval);
}
