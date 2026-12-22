package Perl5Scanner::Pipeline;
use strictures 2;
use experimental qw( signatures postderef );

use Exporter 'import';
use List::Util 'min';
use Path::Tiny 'path';
use Perl5Scanner::Files qw( read_json write_json now_iso iso_time iso_epoch );
use Perl5Scanner::Pipeline::DiskSpace qw( record_disk_space disk_space );
use Perl5Scanner::Review qw( pending_reviews review_capacity );
use Perl5Scanner::Review::Impact 'pending_impacts';
use Perl5Scanner::Review::Merge 'pending_merges';
use Perl5Scanner::Review::Consolidate 'pending_consolidations';
use Perl5Scanner::Review::Platforms 'pending_platforms';
use Perl5Scanner::Review::Second 'pending_second_reviews';

our @EXPORT_OK = qw( pipeline_status write_pipeline_status );

=head1 NAME

Perl5Scanner::Pipeline - what the pipeline is doing, for the status panel on the index

=head1 SYNOPSIS

    use Perl5Scanner::Pipeline 'write_pipeline_status';
    write_pipeline_status($config);

=head2 pipeline_status

    my $status = pipeline_status($config);

Returns a hashref with C<run> (the phase file that C<deploy/run> writes into
the state directory), C<github_check> (written by C<bin/fetch>),
C<reviews_running> (each with C<kind>, C<review>, C<second>, C<merge>,
C<consolidate>, C<impact> or C<platforms>, number, sha, title, C<started_at> and,
for reviews, C<eta>), C<waiting> (revisions queued but not being reviewed),
C<reviewed_once>, C<unmerged>, C<unconsolidated>, C<unrated> and C<untagged>
(reviewed revisions that still need a second review, whose two reviews weren't
merged, that still need to be consolidated with the previous head's report, that
have no impact rating, or no platform tags, not counting one being worked on),
C<review_limit> (C<max_reviews_per_day>, without any boost),
C<reviews_left> (boost included) and C<next_review_slot_at> (see
L<Perl5Scanner::Review/review_capacity>),
C<typical_review_seconds> (the median of the last 30 finished reviews),
C<last_review> (number and C<reviewed_at> of the newest finished review, or
undef), C<disk_space> (see L<Perl5Scanner::Pipeline::DiskSpace/disk_space>) and
C<schedule_minutes>.

=cut

sub pipeline_status ($config) {
    my $state_dir = path( $config->{state_dir} );
    my $run       = read_json( $state_dir->child("pipeline-phase.json"), { state => "unknown" } );
    my $typical   = typical_review_seconds($state_dir);
    my @running   = ( $run->{state} eq "running" and ( $run->{phase} // "" ) eq "review" )         #
      ? running_reviews( $state_dir, $typical ) : ();
    my $capacity = review_capacity($config);
    return {
        generated_at     => now_iso(),
        schedule_minutes => $config->{schedule_minutes},
        run              => $run,
        github_check     => read_json( $state_dir->child("fetch.json") ),
        reviews_running  => \@running,
        waiting          => unstarted( review      => \@running, pending_reviews($config) ),
        reviewed_once    => unstarted( second      => \@running, pending_second_reviews($config) ),
        unmerged         => unstarted( merge       => \@running, pending_merges($config) ),
        unconsolidated   => unstarted( consolidate => \@running, pending_consolidations($config) ),
        unrated          => unstarted( impact      => \@running, pending_impacts($config) ),
        untagged         => unstarted( platforms   => \@running, pending_platforms($config) ),
        review_limit           => $config->{max_reviews_per_day},
        reviews_left           => $capacity->{left} + $capacity->{boost_left},
        next_review_slot_at    => $capacity->{next_slot_at},
        typical_review_seconds => $typical,
        last_review            => last_review($state_dir),
        disk_space             => disk_space($config),
    };
}

# Looks for each pending revision among the running ones, because a revision whose
# last attempt is running isn't pending anymore.
sub unstarted ( $kind, $running, @pending ) {
    my %is_running = map +( "$_->{number} $_->{sha}" => 1 ), grep $_->{kind} eq $kind, $running->@*;
    return scalar grep !$is_running{"$_->{number} ${\ $_->{dir}->basename }"}, @pending;
}

sub typical_review_seconds ($state_dir) {
    my @durations = map duration($_), grep +( ( $_->{status} // "" ) eq "reviewed" ),
      map read_json($_), all_meta_files($state_dir);
    @durations = ( sort { $b->[0] cmp $a->[0] } @durations )[ 0 .. min( 29, $#durations ) ];
    my @seconds = sort { $a <=> $b } map $_->[1], @durations;
    return undef if not @seconds;
    return $seconds[ $#seconds / 2 ];
}

sub last_review ($state_dir) {
    my ($newest) = sort { $b->{reviewed_at} cmp $a->{reviewed_at} }
      grep +( ( $_->{status} // "" ) eq "reviewed" and $_->{reviewed_at} ),
      map +{ read_json($_)->%*, number => 0 + $_->parent->parent->basename },
      all_meta_files($state_dir);
    return $newest ? { $newest->%{qw( number reviewed_at )} } : undef;
}

sub all_meta_files ($state_dir) { revision_files( $state_dir, "meta.json" ) }

sub revision_files ( $state_dir, $name ) {
    my $reviews = $state_dir->child("reviews");
    return if not $reviews->exists;
    return grep $_->exists, map $_->child($name), map $_->children, grep -d, $reviews->children;
}

sub duration ($meta) {
    return if not $meta->{last_attempt_at} or not $meta->{reviewed_at};
    return [
        $meta->{reviewed_at},
        iso_epoch( $meta->{reviewed_at} ) - iso_epoch( $meta->{last_attempt_at} )
    ];
}

my %kind_of_file = (
    "meta.json"        => "review",
    "second.json"      => "second",
    "merge.json"       => "merge",
    "consolidate.json" => "consolidate",
    "impact.json"      => "impact",
    "platforms.json"   => "platforms",
);

sub running_reviews ( $state_dir, $typical ) {
    my @running;
    for my $file ( map revision_files( $state_dir, $_ ),
        qw( meta.json second.json merge.json consolidate.json impact.json platforms.json ) )
    {
        my $meta = read_json($file);
        next if ( $meta->{status} // "" ) ne "running";
        my $kind = $kind_of_file{ $file->basename };
        my ( $sha_dir, $number ) = ( $file->parent, $file->parent->parent->basename );
        my $pull =
          read_json( $state_dir->child( queue => $number, $sha_dir->basename, "pr.json" ), {} );
        push @running,
          {
            kind       => $kind,
            number     => $number,
            sha        => $sha_dir->basename,
            title      => $pull->{title},
            started_at => $meta->{last_attempt_at},
            eta        => ( $typical and $kind eq "review" )
            ? iso_time( iso_epoch( $meta->{last_attempt_at} ) + $typical )
            : undef,
          };
    }
    return @running;
}

=head2 write_pipeline_status

    write_pipeline_status($config);

Records the free disk space, and writes L</pipeline_status> to C<pipeline.json> in
the output directory.

=cut

sub write_pipeline_status ($config) {
    record_disk_space($config);
    write_json( path( $config->{out_dir} )->child("pipeline.json"), pipeline_status($config) );
    return;
}

1;
