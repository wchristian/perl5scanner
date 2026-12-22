package Perl5Scanner::Review::Consolidate;
use strictures 2;
use experimental qw( signatures postderef );

use Exporter 'import';
use Path::Tiny 'path';
use Perl5Scanner::Files 'read_json';
use Perl5Scanner::Review qw( parse_review fill_prompt checkout_values %finding_fields );
use Perl5Scanner::Review::Merge qw( shown_review labelled_report );
use Perl5Scanner::Review::FollowUp qw( pending_follow_ups run_follow_up );

our @EXPORT_OK = qw( pending_consolidations consolidate_reviews parse_consolidation );

=head1 NAME

Perl5Scanner::Review::Consolidate - keep the problems of the previous head's report that a push didn't fix

=head1 SYNOPSIS

    my ($pending) = pending_consolidations($config);
    my $record = consolidate_reviews( $config, $pending );
    my $review = shown_review( $pending->{dir} );

Each push is reviewed from scratch, and two reviews of the same code find partly
different problems. So without this step, a problem that the report of the previous
head named can be missing from the new report although the push didn't fix it.

Once a revision's reviews are merged (see L<Perl5Scanner::Review::Merge>), Claude Code
checks each finding of the report published for the previous head against the new
head: whether a new finding names the same problem, or whether the problem is still
there, was fixed by the push, or never existed. The new report's findings stay as
they are, and the findings of the previous report that are still there are added to
them. This is a follow-up (see L<Perl5Scanner::Review::FollowUp>) that adds
C<summary>, C<verdict> and C<findings> to its record, C<consolidate.json>, and
C<consolidate-claude.json> has the decision and reason for every finding of the
previous report.

=head2 pending_consolidations

Returns the revisions to consolidate, newest pull request first, each as a hashref
with C<dir>, C<number> and C<previous>, the directory of the previous head. In
scalar context, returns how many there are. A revision counts when it is the newest
reviewed head of an open pull request, its reviews are merged, and the report shown
for the head reviewed before it has findings.

=cut

sub pending_consolidations ($config) {
    my $prs     = read_json( path( $config->{state_dir} )->child("prs.json"), {} );
    my @pending = map with_previous($_),
      grep +( ( $prs->{ $_->{number} }{state} // "" ) eq "open" ),
      pending_follow_ups( $config, "consolidate", "consolidated" );
    return @pending;
}

sub with_previous ($pending) {
    my ( $newest, $previous ) = sort { reviewed_at($b) cmp reviewed_at($a) }
      grep $_->child("review.json")->exists, grep -d, $pending->{dir}->parent->children;
    return if "$newest" ne "$pending->{dir}" or not is_merged($newest);
    return if not $previous                  or not shown_review($previous)->{findings}->@*;
    return { $pending->%*, previous => $previous };
}

sub reviewed_at ($dir) { read_json( $dir->child("meta.json"), {} )->{reviewed_at} // "" }

sub is_merged ($dir) { ( read_json( $dir->child("merge.json"), {} )->{status} // "" ) eq "merged" }

=head2 consolidate_reviews

    my $record = consolidate_reviews( $config, $pending );

Consolidates the merged review of one pending revision with the report shown for
the previous head, and returns the C<consolidate.json> data.

=cut

my %is_shown = (
    matched   => 0,
    confirmed => 1,
    corrected => 1,
    unsettled => 1,
    fixed     => 0,
    refuted   => 0,
    no_action => 0,
);

my %entry = (
    type       => "object",
    properties => {
        %finding_fields{qw( category severity text )},
        label   => { type => "string" },
        same_as => { type => "array",  items => { type => "string" } },
        status  => { type => "string", enum  => [ sort keys %is_shown ] },
        reason  => { type => "string" },
    },
);
$entry{required} = [ sort keys $entry{properties}->%* ];

my %schema = (
    type       => "object",
    required   => [qw( verdict previous )],
    properties =>
      { verdict => { type => "string" }, previous => { type => "array", items => \%entry } },
);

my @pull_files = qw( pr.md pr.diff commits.diff issues.md );

# Runs in a folder of its own, so that the previous head's diff can sit next to the
# new one without being written into the revision's directory.
sub consolidate_reviews ( $config, $pending ) {
    my ( $dir, $previous_dir ) = $pending->@{qw( dir previous )};
    my $new      = { read_json( $dir->child("merge.json") )->%{qw( summary verdict findings )} };
    my $previous = shown_review($previous_dir);
    my $run_dir  = $dir->child("consolidate");
    $run_dir->mkpath;
    $_->copy( $run_dir->child( $_->basename ) )
      for grep $_->exists, map $dir->child($_), @pull_files;
    my $previous_diff = $previous_dir->child("pr.diff");
    $previous_diff->copy( $run_dir->child("previous.diff") ) if $previous_diff->exists;
    my $reports = labelled_report( N => $new->{findings}->@* )
      . labelled_report( P => $previous->{findings}->@* );
    my $record = run_follow_up(
        $config, $dir,
        name        => "consolidate",
        done_status => "consolidated",
        run_dir     => $run_dir,
        prompt      => fill_prompt(
            $config->{consolidate_prompt}, checkout_values($config),
            previous_sha => $previous_dir->basename,
            reports      => $reports,
        ),
        schema => \%schema,
        parse  => sub ($data) { parse_consolidation( $data, $new, $previous->{findings}->@* ) },
    );
    $run_dir->remove_tree;
    return $record;
}

=head2 parse_consolidation

    my ( $review, $error ) = parse_consolidation( $answer, $new_review, @previous_findings );

Turns Claude's decoded answer into a review like the one of
L<Perl5Scanner::Review/parse_review>, or returns undef and an error message. The
review has the summary of the new review, Claude's verdict, and the new review's
findings together with the previous findings that Claude found still there, the
most severe first. The answer needs exactly one entry for each previous finding
(labelled C<P1>, C<P2> and so on), and matched ones have to name findings of the
new review (C<N1>, C<N2> and so on). C<checked> is false for the previous findings
that Claude couldn't settle.

=cut

my %rank = ( high => 0, med => 1, low => 2 );

sub parse_consolidation ( $data, $new, @previous ) {
    return ( undef, "no structured answer" )    if ref $data ne "HASH";
    return ( undef, "verdict is not a string" ) if ref( $data->{verdict} // [] );
    my $entries = $data->{previous};
    return ( undef, "previous is not a list" )    if ref $entries ne "ARRAY";
    return ( undef, "an entry is not an object" ) if grep ref ne "HASH", $entries->@*;
    return ( undef, "unknown status" )            if grep !has_status($_), $entries->@*;
    return ( undef, "same_as is not a list" ) if grep ref $_->{same_as} ne "ARRAY", $entries->@*;
    my @labels = map "P$_", 1 .. @previous;
    my %count;
    $count{ $_->{label} // "" }++ for $entries->@*;
    my @decided = grep $count{$_}, @labels;
    return ( undef, "no decision about @{[ grep !$count{$_}, @labels ]}" ) if @decided < @labels;
    return ( undef, "unknown or repeated labels" ) if $entries->@* > @labels;
    my %is_new = map +( "N$_" => 1 ), 1 .. $new->{findings}->@*;
    return ( undef, "a matched finding names no new finding" )
      if grep +( $_->{status} eq "matched" and not is_all_new( \%is_new, $_->{same_as}->@* ) ),
      $entries->@*;
    my @kept = grep $is_shown{ $_->{status} }, $entries->@*;
    return ( undef, "a kept finding has no text" ) if grep !length( $_->{text} // "" ), @kept;
    my @carried = map +{ $_->%*, checked => $_->{status} ne "unsettled" }, @kept;
    my @findings =
      sort { $rank{ $a->{severity} } <=> $rank{ $b->{severity} } } $new->{findings}->@*, @carried;
    return parse_review(
        { summary => $new->{summary}, verdict => $data->{verdict}, findings => \@findings } );
}

sub has_status ($entry) { defined $is_shown{ $entry->{status} // "" } }

sub is_all_new ( $is_new, @labels ) { @labels and not grep !$is_new->{$_}, @labels }

1;
