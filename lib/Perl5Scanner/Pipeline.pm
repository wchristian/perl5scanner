package Perl5Scanner::Pipeline;
use strictures 2;
use experimental qw( signatures postderef );

use Exporter 'import';
use List::Util 'min';
use Path::Tiny 'path';
use Time::Piece;
use Perl5Scanner::Files qw( read_json write_json now_iso );
use Perl5Scanner::Review qw( pending_reviews reviews_started_today );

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
C<reviews_running> (each with number, title, C<started_at> and C<eta>),
C<waiting> (revisions queued but not being reviewed), C<reviews_left_today>,
C<typical_review_seconds> (the median of the last 30 finished reviews),
C<last_review> (number and C<reviewed_at> of the newest finished review, or
undef) and C<schedule_minutes>.

=cut

sub pipeline_status ($config) {
    my $state_dir = path( $config->{state_dir} );
    my $run       = read_json( $state_dir->child("pipeline-phase.json"), { state => "unknown" } );
    my $typical   = typical_review_seconds($state_dir);
    my @running   = ( $run->{state} eq "running" and ( $run->{phase} // "" ) eq "review" )         #
      ? running_reviews( $state_dir, $typical ) : ();
    my $left_today = $config->{max_reviews_per_day} - reviews_started_today($config);
    return {
        generated_at           => now_iso(),
        schedule_minutes       => $config->{schedule_minutes},
        run                    => $run,
        github_check           => read_json( $state_dir->child("fetch.json") ),
        reviews_running        => \@running,
        waiting                => pending_reviews($config) - @running,
        reviews_left_today     => $left_today < 0 ? 0 : $left_today,
        typical_review_seconds => $typical,
        last_review            => last_review($state_dir),
    };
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

sub all_meta_files ($state_dir) {
    my $reviews = $state_dir->child("reviews");
    return if not $reviews->exists;
    return grep $_->exists, map $_->child("meta.json"), map $_->children, grep -d,
      $reviews->children;
}

sub duration ($meta) {
    return if not $meta->{last_attempt_at} or not $meta->{reviewed_at};
    return [ $meta->{reviewed_at},
        epoch( $meta->{reviewed_at} ) - epoch( $meta->{last_attempt_at} ) ];
}

sub epoch ($iso) { Time::Piece->strptime( $iso, "%Y-%m-%dT%H:%M:%SZ" )->epoch }

sub running_reviews ( $state_dir, $typical ) {
    my @running;
    for my $meta_file ( all_meta_files($state_dir) ) {
        my $meta = read_json($meta_file);
        next if ( $meta->{status} // "" ) ne "running";
        my ( $sha_dir, $number ) = ( $meta_file->parent, $meta_file->parent->parent->basename );
        my $pull =
          read_json( $state_dir->child( queue => $number, $sha_dir->basename, "pr.json" ), {} );
        push @running,
          {
            number     => $number,
            title      => $pull->{title},
            started_at => $meta->{last_attempt_at},
            eta        => $typical ? iso( epoch( $meta->{last_attempt_at} ) + $typical ) : undef,
          };
    }
    return @running;
}

sub iso ($epoch) { gmtime($epoch)->strftime("%Y-%m-%dT%H:%M:%SZ") }

=head2 write_pipeline_status

    write_pipeline_status($config);

Writes L</pipeline_status> to C<pipeline.json> in the output directory.

=cut

sub write_pipeline_status ($config)    #
{ write_json( path( $config->{out_dir} )->child("pipeline.json"), pipeline_status($config) ) }

1;
