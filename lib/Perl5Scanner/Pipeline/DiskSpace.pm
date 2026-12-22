package Perl5Scanner::Pipeline::DiskSpace;
use strictures 2;
use experimental qw( signatures postderef );

use Exporter 'import';
use Filesys::Df 'df';
use Path::Tiny 'path';
use Statistics::LineFit;
use Perl5Scanner::Files qw( read_json write_json now_iso iso_time iso_epoch );

our @EXPORT_OK = qw( record_disk_space disk_space forecast );

=head1 NAME

Perl5Scanner::Pipeline::DiskSpace - how much disk space is left, and when it runs out

=head1 SYNOPSIS

    use Perl5Scanner::Pipeline::DiskSpace qw( record_disk_space disk_space );
    record_disk_space($config);
    my $space = disk_space($config);

=head2 record_disk_space

Adds the free space of the drive with the state directory to C<disk-space.json>
there, at most once an hour, and drops measurements older than 60 days.

=cut

my $day = 86_400;

sub record_disk_space ($config) {
    my @samples = samples($config);
    return if @samples and time - iso_epoch( $samples[-1]{at} ) < 3600;
    my $oldest = iso_time( time - 60 * $day );
    write_json( samples_file($config),
        [ grep( $_->{at} ge $oldest, @samples ), current_sample($config) ] );
    return;
}

sub samples ($config) { read_json( samples_file($config), [] )->@* }

sub samples_file ($config) { path( $config->{state_dir} )->child("disk-space.json") }

sub current_sample ($config)    #
{ +{ at => now_iso(), free_bytes => df( $config->{state_dir}, 1 )->{bavail} } }

=head2 disk_space

Returns a hashref with C<free_bytes> and C<size_bytes> of the drive with the
state directory, and the L</forecast> from the recorded measurements.

=cut

sub disk_space ($config) {
    my $current = current_sample($config);
    return {
        free_bytes => $current->{free_bytes},
        size_bytes => df( $config->{state_dir}, 1 )->{blocks},
        forecast( samples($config), $current ),
    };
}

=head2 forecast

    my %forecast = forecast( { at => "2026-12-23T10:00:00Z", free_bytes => 35e9 }, ... );

Takes measurements, the oldest first, and returns C<bytes_per_day>, the smoothed
change of the free space (negative while the drive fills up), and C<full_at>, when
the drive is full if that goes on, or undef if that takes more than 10 years or
never happens. Before there are measurements from a whole day, it only returns
C<estimate_from>, the time from which there are.

=cut

sub forecast (@samples) {
    my $estimate_from = iso_epoch( $samples[0]{at} ) + $day;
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
# so that half of a change in the daily use shows after about a week.
sub smoothed_change ( $now, @samples ) {
    my @days = map +( iso_epoch( $_->{at} ) - $now ) / $day, @samples;
    my $line = Statistics::LineFit->new;
    die "can't fit a line to the disk space\n" unless    #
      $line->setData( \@days, [ map $_->{free_bytes}, @samples ], [ map 2**( $_ / 3 ), @days ] );
    my ( undef, $slope ) = $line->coefficients;
    return $slope;
}

1;
