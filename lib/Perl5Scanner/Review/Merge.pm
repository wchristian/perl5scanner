package Perl5Scanner::Review::Merge;
use strictures 2;
use experimental qw( signatures postderef );

use Exporter 'import';
use Perl5Scanner::Files 'read_json';
use Perl5Scanner::Review
  qw( parse_review fill_prompt checkout_values review_schema %finding_fields );
use Perl5Scanner::Review::Filter 'filtered_review';
use Perl5Scanner::Review::FollowUp qw( pending_follow_ups run_follow_up );

our @EXPORT_OK = qw( pending_merges merge_reviews parse_merge shown_review labelled_report );

=head1 NAME

Perl5Scanner::Review::Merge - check the findings of both reviews and combine them into one

=head1 SYNOPSIS

    my ($pending) = pending_merges($config);
    my $merged = merge_reviews( $config, $pending );
    my $review = shown_review( $pending->{dir} );

Once a revision has its second review (see L<Perl5Scanner::Review::Second>), Claude
Code tries to refute each finding of both reviews, joins those that report the same
problem and writes one review from what is left. This is a follow-up (see
L<Perl5Scanner::Review::FollowUp>) that adds C<summary>, C<verdict> and C<findings>
to its record, C<merge.json>. Both reviews stay unchanged, and C<merge-claude.json>
has the reason for every decision.

=head2 pending_merges

Returns the revisions with two reviews that weren't merged yet, newest pull request
first, each as a hashref with C<dir> and C<number>. In scalar context, returns how
many there are.

=cut

sub pending_merges ($config) {
    my @pending = grep is_reviewed_again( $_->{dir} ),
      pending_follow_ups( $config, "merge", "merged" );
    return @pending;
}

sub is_reviewed_again ($dir)    #
{ ( read_json( $dir->child("second.json"), {} )->{status} // "" ) eq "reviewed" }

=head2 merge_reviews

    my $merged = merge_reviews( $config, $pending );

Merges the reviews of one pending revision and returns its C<merge.json> data.

=cut

my %is_shown = ( confirmed => 1, corrected => 1, unsettled => 1, refuted => 0, no_action => 0 );

my %entry_fields = (
    %finding_fields{qw( category severity text )},
    sources => { type => "array",  items => { type => "string" } },
    status  => { type => "string", enum  => [ sort keys %is_shown ] },
    reason  => { type => "string" },
);

sub merge_reviews ( $config, $pending ) {
    my ( $first, $second ) = map read_json( $pending->{dir}->child("$_.json") )->{findings},
      qw( review second );
    my $reports = labelled_report( A => $first->@* ) . labelled_report( B => $second->@* );
    my @labels  = ( labels( A => $first->@* ), labels( B => $second->@* ) );
    return run_follow_up(
        $config, $pending->{dir},
        name        => "merge",
        done_status => "merged",
        prompt      =>
          fill_prompt( $config->{merge_prompt}, checkout_values($config), reports => $reports ),
        schema => review_schema(%entry_fields),
        parse  => sub ($data) { parse_merge( $data, @labels ) },
    );
}

=head2 labelled_report

    my $text = labelled_report( A => $review->{findings}->@* );

Returns the findings as a Markdown report for a prompt, titled "Report A", with
each finding under a heading that has its label (C<A1>, C<A2> and so on), its
category and its severity.

=cut

sub labelled_report ( $letter, @findings ) {
    my @labels   = labels( $letter, @findings );
    my @sections = map section( $labels[$_], $findings[$_] ), 0 .. $#findings;
    return join "", "# Report $letter\n\n", @sections ? @sections : "No findings.\n\n";
}

sub section ( $label, $finding )    #
{ "## $label ($finding->{category}, $finding->{severity})\n\n$finding->{text}\n\n" }

sub labels ( $letter, @findings ) { map "$letter$_", 1 .. @findings }

=head2 parse_merge

    my ( $review, $error ) = parse_merge( $result->{structured_output}, qw( A1 A2 B1 ) );

Turns Claude's decoded answer into a review like the one of
L<Perl5Scanner::Review/parse_review>, without the findings that Claude refuted or
that ask for nothing, or returns undef and an error message. The labels are those
of the findings in both reviews. Each of them has to be named in the C<sources> of
the answer, so that no finding gets lost without a decision. C<checked> is true for
findings that Claude confirmed or corrected.

=cut

sub parse_merge ( $data, @labels ) {
    return ( undef, "no structured answer" ) if ref $data ne "HASH";
    my $entries = $data->{findings};
    return ( undef, "findings is not a list" )     if ref $entries ne "ARRAY";
    return ( undef, "a finding is not an object" ) if grep ref ne "HASH", $entries->@*;
    return ( undef, "unknown status" )             if grep !has_status($_), $entries->@*;
    return ( undef, "the sources of a finding are not a list" )
      if grep ref $_->{sources} ne "ARRAY", $entries->@*;
    my %decided = map +( $_ => 1 ), map $_->{sources}->@*, $entries->@*;
    my @missing = grep !delete $decided{$_}, @labels;
    return ( undef, "no decision about @missing" )                 if @missing;
    return ( undef, "unknown sources: @{[ sort keys %decided ]}" ) if %decided;
    my @shown = grep $is_shown{ $_->{status} }, $entries->@*;
    return ( undef, "a finding has no text" ) if grep !length( $_->{text} // "" ), @shown;
    my @findings = map +{ $_->%*, checked => $_->{status} ne "unsettled" }, @shown;
    return parse_review( { $data->%*, findings => \@findings } );
}

sub has_status ($entry) { defined $is_shown{ $entry->{status} // "" } }

=head2 shown_review

    my $review = shown_review($dir);

Returns the review to publish for a revision's directory: the consolidated one (see
L<Perl5Scanner::Review::Consolidate>), the merged one as long as there is no
consolidated one, or the first one as long as there is no merged one. Older reviews,
which weren't merged, come without the findings that
L<a filter|Perl5Scanner::Review::Filter> dropped.

=cut

sub shown_review ($dir) {
    my $consolidated = read_json( $dir->child("consolidate.json"), {} );
    return { $consolidated->%{qw( summary verdict findings )} } if $consolidated->{findings};
    my $merged = read_json( $dir->child("merge.json"), {} );
    return { $merged->%{qw( summary verdict findings )} } if $merged->{findings};
    return filtered_review( read_json( $dir->child("review.json") ),
        read_json( $dir->child("filter.json"), {} ) );
}

1;
