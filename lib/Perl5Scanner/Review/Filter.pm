package Perl5Scanner::Review::Filter;
use strictures 2;
use experimental qw( signatures postderef );

use Exporter 'import';
use Cpanel::JSON::XS ();
use Perl5Scanner::Files 'read_json';
use Perl5Scanner::Review 'fill_prompt';
use Perl5Scanner::Review::FollowUp qw( pending_follow_ups run_follow_up );

our @EXPORT_OK = qw( pending_filters filter_findings parse_filter filtered_review );

my %decision_fields = (
    number => { type => "integer" },
    keep   => { type => "boolean" },
    reason => { type => "string" },
);
my %answer_schema = (
    type       => "object",
    required   => [qw( decisions verdict )],
    properties => {
        decisions => {
            type  => "array",
            items => {
                type       => "object",
                required   => [ sort keys %decision_fields ],
                properties => \%decision_fields,
            },
        },
        verdict => { type => "string" },
    },
);

=head1 NAME

Perl5Scanner::Review::Filter - leave findings that ask for nothing out of a review

=head1 SYNOPSIS

    my ($pending) = pending_filters($config);
    my $filter = filter_findings( $config, $pending );
    my $shown  = filtered_review( $review, $filter );

Once a revision has its review, Claude Code decides which of its findings with
severity C<low> ask for nothing, such as a missing test where none is possible.
This is a follow-up (see L<Perl5Scanner::Review::FollowUp>) that adds C<dropped>
and C<verdict> to its record, C<filter.json>. The review itself stays unchanged.

=head2 pending_filters

Returns the reviewed revisions that have findings with severity C<low> and
weren't filtered yet, newest pull request first, each as a hashref with C<dir>
and C<number>. In scalar context, returns how many there are.

=cut

sub pending_filters ($config) {
    my @pending = grep has_low_finding( $_->{dir} ),
      pending_follow_ups( $config, "filter", "filtered" );
    return @pending;
}

sub has_low_finding ($dir) {
    my $review = read_json( $dir->child("review.json") );
    return scalar grep $_->{severity} eq "low", ( $review->{findings} // [] )->@*;
}

=head2 filter_findings

    my $filter = filter_findings( $config, $pending );

Filters one pending revision and returns its C<filter.json> data.

=cut

my $json = Cpanel::JSON::XS->new->canonical->pretty;

sub filter_findings ( $config, $pending ) {
    my $review   = read_json( $pending->{dir}->child("review.json") );
    my @findings = $review->{findings}->@*;
    my @numbered = map +{ $findings[$_]->%*, number => $_ + 1 }, 0 .. $#findings;
    my $report   = $json->encode( { $review->%*, findings => \@numbered } );
    return run_follow_up(
        $config, $pending->{dir},
        name        => "filter",
        done_status => "filtered",
        prompt      => fill_prompt( $config->{filter_prompt}, report => $report ),
        schema      => \%answer_schema,
        parse       => sub ($data) { parse_filter( $data, @findings ) },
    );
}

=head2 parse_filter

    my ( $filter, $error ) = parse_filter( $result->{structured_output}, @findings );

Takes the dropped findings out of Claude's decoded answer and returns them as
C<dropped>, a list of hashrefs with C<number>, counted from 1, and C<reason>,
together with the new C<verdict>, or undef and an error message. Findings with
severity C<high> or C<med> are always kept, whatever the answer says.

=cut

sub parse_filter ( $data, @findings ) {
    return ( undef, "no structured answer" ) if ref $data ne "HASH";
    my ( $decisions, $verdict ) = $data->@{qw( decisions verdict )};
    return ( undef, "decisions is not a list" ) if ref $decisions ne "ARRAY";
    return ( undef, "verdict is not a string" ) if ref( $verdict // [] );
    my %is_low  = map +( $_ => 1 ), grep $findings[ $_ - 1 ]{severity} eq "low", 1 .. @findings;
    my @dropped = grep +( not $_->{keep} and $is_low{ $_->{number} } ), $decisions->@*;
    return { dropped => [ map +{ $_->%{qw( number reason )} }, @dropped ], verdict => $verdict };
}

=head2 filtered_review

    my $shown = filtered_review( $review, $filter );

Returns the review without the dropped findings and with the filter's verdict, or
the review itself if nothing was dropped.

=cut

sub filtered_review ( $review, $filter ) {
    my %dropped = map +( $_->{number} => 1 ), ( $filter->{dropped} // [] )->@*;
    return $review if not %dropped;
    my @findings = $review->{findings}->@*;
    my @kept     = map $findings[ $_ - 1 ], grep !$dropped{$_}, 1 .. @findings;
    return { $review->%*, verdict => $filter->{verdict}, findings => \@kept };
}

1;
