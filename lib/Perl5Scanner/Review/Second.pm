package Perl5Scanner::Review::Second;
use strictures 2;
use experimental qw( signatures postderef );

use Exporter 'import';
use Perl5Scanner::Files 'read_json';
use Perl5Scanner::Review qw( parse_review fill_prompt checkout_values review_schema );
use Perl5Scanner::Review::FollowUp qw( pending_follow_ups run_follow_up );

our @EXPORT_OK = qw( pending_second_reviews review_again );

=head1 NAME

Perl5Scanner::Review::Second - review a revision a second time, independently of the first review

=head1 SYNOPSIS

    my ($pending) = pending_second_reviews($config);
    my $second = review_again( $config, $pending );

Two reviews of the same revision find partly different problems, so each revision
gets a second one from the same prompt, and L<Perl5Scanner::Review::Merge> combines
them. This is a follow-up (see L<Perl5Scanner::Review::FollowUp>) that adds
C<summary>, C<verdict> and C<findings> to its record, C<second.json>.

=head2 pending_second_reviews

Returns the reviewed revisions that still need a second review, newest pull request
first, each as a hashref with C<dir> and C<number>. In scalar context, returns how
many there are. Only revisions with C<review_twice> in their C<meta.json> count,
which leaves out those reviewed before there were second reviews and those whose
diff is too large.

=cut

sub pending_second_reviews ($config) {
    my @pending = grep read_json( $_->{dir}->child("meta.json"), {} )->{review_twice},
      pending_follow_ups( $config, "second", "reviewed" );
    return @pending;
}

=head2 review_again

    my $second = review_again( $config, $pending );

Reviews one pending revision and returns its C<second.json> data.

=cut

my @pull_files = qw( pr.md pr.diff commits.diff issues.md );

# Runs in a folder of its own with copies of the pull request's files, because
# Claude could read the first review in the revision's directory.
sub review_again ( $config, $pending ) {
    my $dir     = $pending->{dir};
    my $run_dir = $dir->child("second");
    $run_dir->mkpath;
    $_->copy( $run_dir->child( $_->basename ) )
      for grep $_->exists, map $dir->child($_), @pull_files;
    my $record = run_follow_up(
        $config, $dir,
        name        => "second",
        done_status => "reviewed",
        run_dir     => $run_dir,
        prompt      => fill_prompt( $config->{prompt}, checkout_values($config) ),
        schema      => review_schema(),
        parse       => \&parse_review,
    );
    $run_dir->remove_tree;
    return $record;
}

1;
