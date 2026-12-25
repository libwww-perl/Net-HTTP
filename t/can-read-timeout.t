use strict;
use warnings;
use Test::More;
use Time::HiRes        ();
use Net::HTTP::Methods ();

# Real select() and returning signals on an isolated pipe; no network.
# Windows select() does not accept ordinary pipe handles.
plan skip_all => 'Requires selectable pipes and fractional alarms'
    if $^O eq 'MSWin32'
    || !eval { Time::HiRes::d_ualarm() && Time::HiRes::d_usleep() };

sub pipe_pair {
    pipe( my $reader, my $writer ) or die "pipe: $!";
    bless $reader, 'Net::HTTP::Methods';
    return ( $reader, $writer );
}

my ( $reader, $writer ) = pipe_pair();
my $selectable = eval {
           !$reader->can_read(0)
        && syswrite( $writer, 'a' ) == 1
        && $reader->can_read(0);
};
plan skip_all => 'select() does not support this platform pipe'
    unless $selectable;

plan tests => 15;

ok(
    $reader->can_read(undef),
    'explicit undefined timeout returns when ready'
);
ok( $reader->can_read(), 'default undefined timeout returns when ready' );
my $byte;
is( sysread( $reader, $byte, 1 ), 1,   'drained pipe' );
is( $byte,                        'a', 'read data unchanged' );
ok( !$reader->can_read(0), 'zero timeout does not wait on empty pipe' );

my $uninterrupted = Time::HiRes::time();
ok(
    !$reader->can_read(0.05),
    'uninterrupted positive timeout returns false'
);
cmp_ok(
    Time::HiRes::time() - $uninterrupted, '>=', 0.04,
    'uninterrupted timeout waits for its budget'
);
${*$reader}{io_socket_timeout} = 0.05;
$uninterrupted = Time::HiRes::time();
ok( !$reader->can_read(), 'default positive timeout returns false' );
cmp_ok(
    Time::HiRes::time() - $uninterrupted, '>=', 0.04,
    'default timeout waits for stored budget'
);

# Wait for a real wall-second phase, with bounded retries in case the host
# is overloaded. Both 0.15 s alarm and 0.30 s readiness event are before
# the 0.60 s timeout, but the first alarm crosses a wall-clock second.
sub near_second_end {
    for ( 1 .. 3 ) {
        my $now    = Time::HiRes::time();
        my $target = int($now) + 0.90;
        $target++ if $target <= $now;
        Time::HiRes::sleep( $target - $now );
        my $phase    = Time::HiRes::time();
        my $fraction = $phase - int($phase);
        return 1 if $fraction >= 0.87 && $fraction <= 0.97;
    }
    return;
}

sub interrupted_wait {
    my ($make_ready) = @_;
    my ( $r, $w ) = pipe_pair();
    return unless near_second_end();
    my @ticks;
    local $SIG{ALRM} = sub {
        local $!;
        push @ticks, Time::HiRes::time();
        if ( $make_ready && @ticks == 2 ) {
            syswrite( $w, 'b' ) == 1 or die "signal writer: $!";
        }
        die 'interrupted wait exceeded bounded alarm budget' if @ticks > 15;
    };

    my $started = Time::HiRes::time();
    my $ready;
    my $ok = eval {
        Time::HiRes::ualarm( 150_000, 150_000 );
        $ready = $r->can_read(0.60);
        1;
    };
    my $error   = $@;
    my $elapsed = Time::HiRes::time() - $started;
    Time::HiRes::ualarm(0);
    die $error unless $ok;
    return
           unless @ticks
        && int( $ticks[0] ) > int($started)
        && $ticks[0] - $started <= 0.30
        && $elapsed >= 0;
    return ( $ready, $elapsed, scalar @ticks, $r, $w );
}

SKIP: {
    my @run = interrupted_wait(1);
    skip 'Could not exercise wall-second crossing within bounded timing', 3
        unless @run;
    my ( $ready, $elapsed, $ticks, $r ) = @run;
    ok( $ready, 'returning alarm does not exhaust fractional read timeout' );
    ok( $ticks >= 2, 'second alarm delivered data before original deadline' );
    my $received = '';
    ok(
        $ready && sysread( $r, $received, 1 ) == 1 && $received eq 'b',
        'readiness corresponds to intact data'
    );
    diag sprintf(
        'ready=%d elapsed=%.3f s alarms=%d', $ready || 0, $elapsed,
        $ticks
    );
}

SKIP: {
    my @run = interrupted_wait(0);
    skip 'Could not exercise wall-second crossing within bounded timing', 3
        unless @run;
    my ( $ready, $elapsed, $ticks ) = @run;
    ok( !$ready, 'returning alarms without data still time out' );
    cmp_ok(
        $elapsed, '>=', 0.50,
        'fractional timeout is not prematurely exhausted'
    );
    cmp_ok( $elapsed, '<', 1.50, 'interruptions do not restart the timeout' );
    diag sprintf(
        'ready=%d elapsed=%.3f s alarms=%d', $ready || 0, $elapsed,
        $ticks
    );
}
