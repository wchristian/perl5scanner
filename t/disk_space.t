# Tests Perl5Scanner::Pipeline::DiskSpace, which tracks the free disk space and
# estimates when the drive is full.
use Test2::V0;
use strictures 2;
use experimental qw( signatures postderef );

use FindBin;
use lib "$FindBin::Bin/../lib";
use Path::Tiny 'tempdir';
use Perl5Scanner::Files qw( read_json write_json iso_time );
use Perl5Scanner::Pipeline::DiskSpace qw( track_disk_space measuring_interval forecast );

my $START = 1_796_904_000;    # 2026-12-10T12:00:00Z

# One measurement an hour, with the free space in GB given by the day.
sub hourly ( $days, $free ) {
    return map +{
        at         => iso_time( $START + $_ * 3600 ),
        free_bytes => int 1e9 * $free->( $_ / 24 )
      },
      0 .. $days * 24;
}

sub mb_per_day (%forecast) { sprintf "%.0f", $forecast{bytes_per_day} / 1e6 }

subtest "a steady loss gives its rate and the day the drive is full" => sub {
    my %forecast = forecast( hourly( 20, sub ($day) { 30 - 0.1 * $day } ) );
    is mb_per_day(%forecast), -100;
    is substr( $forecast{full_at}, 0, 10 ), "2027-10-06", "300 days after the first day";
};

subtest "recent days count more than old ones" => sub {
    my %forecast =
      forecast( hourly( 37, sub ($day) { 30 - ( $day > 30 ? 0.1 * ( $day - 30 ) : 0 ) } ) );
    ok mb_per_day(%forecast) < -40, "about half of the last week's 100 MB a day shows";
    ok mb_per_day(%forecast) > -60, "and not all of it";
};

subtest "a big cleanup doesn't hide that the drive fills up" => sub {
    my %forecast =
      forecast( hourly( 20, sub ($day) { 30 - 0.1 * $day + ( $day > 15 ? 8 : 0 ) } ) );
    is mb_per_day(%forecast), -100;
    is substr( $forecast{full_at}, 0, 7 ), "2027-12", "the freed space adds 80 days";
};

subtest "a sudden flood doesn't count as the usual rate" => sub {
    is mb_per_day(
        forecast( hourly( 20, sub ($day) { 30 - 0.1 * $day - ( $day > 15 ? 5 : 0 ) } ) ) ), -100;
};

subtest "a drive that gets emptier never fills up" => sub {
    my %forecast = forecast( hourly( 5, sub ($day) { 30 + 0.1 * $day } ) );
    is mb_per_day(%forecast), 100;
    is $forecast{full_at},    undef;
};

subtest "a drive with constant space never fills up" => sub {
    is {
        forecast( hourly( 5, sub ($day) { 30 } ) )
    }, { bytes_per_day => 0, full_at => undef };
};

subtest "a drive that takes more than 10 years to fill has no date" => sub {
    my %forecast = forecast( hourly( 5, sub ($day) { 30 - 0.001 * $day } ) );
    is mb_per_day(%forecast), -1;
    is $forecast{full_at},    undef;
};

subtest "many measurements at the start don't outweigh the few later ones" => sub {
    my $free     = sub ($day) { $day < 1 ? 30 - $day : 29 - 0.1 * ( $day - 1 ) };
    my @minutely = map +{
        at         => iso_time( $START + $_ * 60 ),
        free_bytes => int 1e9 * $free->( $_ / 1440 )
      },
      0 .. 1439;
    my @six_hourly = map +{
        at         => iso_time( $START + $_ * 21_600 ),
        free_bytes => int 1e9 * $free->( $_ / 4 )
      },
      4 .. 60;
    my %even = forecast( hourly( 15, $free ) );
    my %got  = forecast( @minutely, @six_hourly );
    is mb_per_day(%got), within( mb_per_day(%even), 5 ), "the same as with hourly measurements";
};

subtest "there is no estimate in the first hour, only when it will come" => sub {
    is { forecast( { at => iso_time($START), free_bytes => 1 } ) },
      { estimate_from => "2026-12-10T13:00:00Z" };
};

sub interval_after ($seconds)    #
{ measuring_interval( map +{ at => iso_time( $START + $_ ) }, 0, $seconds ) }

subtest "the time between measurements grows from a minute to six hours" => sub {
    is interval_after(0),         60,     "the first measurement";
    is interval_after(3600),      60,     "after an hour";
    is interval_after(86_400),    1440,   "after a day";
    is interval_after(1_296_000), 21_600, "after 15 days";
    is interval_after(5_184_000), 21_600, "after 60 days";
};

# Runs track_disk_space with measurements made the given numbers of seconds ago.
sub track (@ages) {
    my $dir     = tempdir;
    my $config  = { state_dir => "$dir/state", out_dir => "$dir/out" };
    my $file    = $dir->child( "state", "disk-space.json" );
    my @samples = map +{ at => iso_time( time - $_ ), free_bytes => 1e9 }, @ages;
    $file->parent->mkpath;
    write_json( $file, \@samples ) if @samples;
    track_disk_space($config);
    return (
        \@samples,
        read_json( $file, [] ),
        read_json( $dir->child( "out", "disk-space.json" ) )
    );
}

subtest "the first measurement is recorded and published" => sub {
    my ( undef, $recorded, $published ) = track();
    is scalar $recorded->@*,      1;
    is $published->{measured_at}, $recorded->[0]{at};
    is $published->{free_bytes},  $recorded->[0]{free_bytes};
    ok $published->{free_bytes} > 0;
    ok $published->{size_bytes} >= $published->{free_bytes};
    ok $published->{estimate_from};
};

subtest "nothing happens before the next measurement is due" => sub {
    my ( $before, $recorded, $published ) = track( 86_400, 600 );
    is $recorded,  $before;
    is $published, undef;
};

subtest "a measurement counts as due when cron starts a little early" => sub {
    my ( undef, $recorded ) = track( 120, 59 );
    is scalar $recorded->@*, 3;
};

subtest "measurements are kept for 60 days" => sub {
    my ( $before, $recorded, $published ) = track( 61 * 86_400, 59 * 86_400, 30_000 );
    is scalar $recorded->@*, 3, "the oldest is gone, and a new one is there";
    is [ $recorded->@[ 0, 1 ] ], [ $before->@[ 1, 2 ] ];
    ok exists $published->{bytes_per_day}, "the forecast is published, too";
};

done_testing;
