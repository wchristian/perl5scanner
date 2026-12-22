package Perl5Scanner::Pipeline::DiskSpace;
use strictures 2;
use experimental qw( signatures postderef );

use Exporter 'import';
use Filesys::Df 'df';
use List::Util qw( max min );
use Path::Tiny 'path';
use Statistics::LineFit;
use Perl5Scanner::Files qw( read_json write_json now_iso iso_time iso_epoch );

our @EXPORT_OK = qw( track_disk_space measuring_interval forecast );

=head1 NAME

Perl5Scanner::Pipeline::DiskSpace - how much disk space is left, and when it runs out

=head1 SYNOPSIS

    use Perl5Scanner::Pipeline::DiskSpace 'track_disk_space';
    track_disk_space($config);

=head2 track_disk_space

Measures the free space of the drive with the state directory, if a measurement is
due (see L</measuring_interval>), and otherwise does nothing. Keeps the
measurements of the last 60 days in C<disk-space.json> in the state directory, and
publishes the newest one as C<disk-space.json> in the output directory, with
C<measured_at>, C<free_bytes>, C<size_bytes> and the L</forecast>.

=cut

my $day = 86_400;

sub track_disk_space ($config) {
    my $file    = path( $config->{state_dir} )->child("disk-space.json");
    my @samples = read_json( $file, [] )->@*;
    # Cron doesn't start its jobs at the exact second, so half a minute early is due, too.
    return if @samples and time - iso_epoch( $samples[-1]{at} ) < measuring_interval(@samples) - 30;
    my $oldest = iso_time( time - 60 * $day );
    my $space  = df( $config->{state_dir}, 1 );
    @samples = grep $_->{at} ge $oldest, @samples;
    push @samples, { at => now_iso(), free_bytes => $space->{bavail} };
    write_json( $file, \@samples );
    write_json(
        path( $config->{out_dir} )->child("disk-space.json"),
        {
            measured_at => $samples[-1]{at},
            free_bytes  => $space->{bavail},
            size_bytes  => $space->{blocks},
            forecast(@samples),
        }
    );
    return;
}

=head2 measuring_interval

    my $seconds = measuring_interval(@samples);

Returns the time between two measurements: a 60th of the time measured so far, but
at least a minute and at most six hours. So it is a minute in the first hour, 24
minutes after a day, and six hours from the 15th day on.

=cut

sub measuring_interval (@samples) {
    my $measured = iso_epoch( $samples[-1]{at} ) - iso_epoch( $samples[0]{at} );
    return min( $day / 4, max( 60, $measured / 60 ) );
}

=head2 forecast

    my %forecast = forecast( { at => "2026-12-23T10:00:00Z", free_bytes => 35e9 }, ... );

Takes measurements, the oldest first, and returns C<bytes_per_day>, the smoothed
change of the free space (negative while the drive fills up), and C<full_at>, when
the drive is full if that goes on, or undef if that takes more than 10 years or
never happens. Before there are measurements from a whole hour, it only returns
C<estimate_from>, the time from which there are.

=cut

sub forecast (@samples) {
    my $estimate_from = iso_epoch( $samples[0]{at} ) + 3600;
    my $now           = iso_epoch( $samples[-1]{at} );
    return ( estimate_from => iso_time($estimate_from) ) if $now < $estimate_from;
    my $change    = smoothed_change( $now, without_jumps(@samples) );
    my $days_left = $change < 0 ? $samples[-1]{free_bytes} / -$change : undef;
    return (
        bytes_per_day => int $change,
        full_at       => ( defined $days_left and $days_left < 3650 )
        ? iso_time( $now + $days_left * $day )
        : undef,
    );
}

# Leaves out changes of more than 1 GB between two measurements by shifting all
# earlier ones, because a big cleanup or a flood of log messages happens once and
# would otherwise bend the trend for weeks.
sub without_jumps (@samples) {
    my $shift = 0;
    my @shifted;
    for my $i ( reverse 0 .. $#samples ) {
        my $change = $i < $#samples ? $samples[ $i + 1 ]{free_bytes} - $samples[$i]{free_bytes} : 0;
        $shift += $change if abs $change > 1e9;
        unshift @shifted, { $samples[$i]->%*, free_bytes => $samples[$i]{free_bytes} + $shift };
    }
    return @shifted;
}

# Fits a line in which a measurement counts half as much for every three days of its age,
# so that half of a change in the daily use shows after about a week. It also counts by
# the time since the measurement before it, because the many measurements of the first
# hours would otherwise outweigh the few of the later days.
sub smoothed_change ( $now, @samples ) {
    my @days    = map +( iso_epoch( $_->{at} ) - $now ) / $day, @samples;
    my @gaps    = map $days[$_] - $days[ $_ - 1 ], 1 .. $#days;
    my @weights = map +( $gaps[0], @gaps )[$_] * 2**( $days[$_] / 3 ), 0 .. $#days;
    my $line    = Statistics::LineFit->new;
    die "can't fit a line to the disk space\n" unless    #
      $line->setData( \@days, [ map $_->{free_bytes}, @samples ], \@weights );
    my ( undef, $slope ) = $line->coefficients;
    return $slope;
}

1;
