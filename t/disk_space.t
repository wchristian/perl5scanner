# Tests Perl5Scanner::Pipeline::DiskSpace, which tracks the free disk space and
# estimates when the drive is full.
use Test2::V0;
use strictures 2;
use experimental qw( signatures postderef );

use FindBin;
use lib "$FindBin::Bin/../lib";
use Path::Tiny 'tempdir';
use Perl5Scanner::Files qw( read_json write_json iso_time );
use Perl5Scanner::Pipeline::DiskSpace qw( record_disk_space disk_space forecast );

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

subtest "there is no estimate on the first day, only when it will come" => sub {
    is { forecast( { at => iso_time($START), free_bytes => 1 } ) },
      { estimate_from => "2026-12-11T12:00:00Z" };
};

subtest "the free space is recorded once an hour and kept for 60 days" => sub {
    my $dir     = tempdir;
    my $config  = { state_dir => "$dir" };
    my $file    = $dir->child("disk-space.json");
    my @samples = map +{ at => iso_time( time - $_ ), free_bytes => 1e9 }, 61 * 86_400, 3700;
    write_json( $file, \@samples );
    record_disk_space($config);
    record_disk_space($config);
    my $recorded = read_json($file);
    is scalar $recorded->@*, 2, "the oldest is gone, and the second call within the hour adds none";
    is $recorded->[0], $samples[1];
    ok $recorded->[1]{free_bytes} > 0;
};

subtest "disk_space works before anything is recorded" => sub {
    my $dir   = tempdir;
    my $space = disk_space( { state_dir => "$dir" } );
    ok $space->{free_bytes} > 0;
    ok $space->{size_bytes} >= $space->{free_bytes};
    ok $space->{estimate_from};
};

done_testing;
