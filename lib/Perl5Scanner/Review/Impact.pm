package Perl5Scanner::Review::Impact;
use strictures 2;
use experimental qw( signatures postderef );

use Exporter 'import';
use Perl5Scanner::Review 'fill_prompt';
use Perl5Scanner::Review::FollowUp qw( pending_follow_ups run_follow_up write_missing_pr_markdown );

our @EXPORT_OK = qw( pending_impacts assess_impact parse_impact );

my %answer_schema = (
    type       => "object",
    required   => [qw( impact reason )],
    properties => {
        impact => { type => "integer", minimum => 0, maximum => 10 },
        reason => { type => "string" },
    },
);

=head1 NAME

Perl5Scanner::Review::Impact - rate how much Perl users would care about a pull request

=head1 SYNOPSIS

    my ($pending) = pending_impacts($config);
    my $impact = assess_impact( $config, $pending );

Once a revision has its review, Claude Code rates from 0 to 10 how much end users
of Perl would care about the pull request. This is a follow-up (see
L<Perl5Scanner::Review::FollowUp>) that adds C<impact> and C<reason> to its
record, C<impact.json>.

=head2 pending_impacts

Returns the reviewed revisions that still need an impact rating, newest pull
request first, each as a hashref with C<dir> and C<number>. In scalar context,
returns how many there are.

=cut

sub pending_impacts ($config) { pending_follow_ups( $config, "impact", "rated" ) }

=head2 assess_impact

    my $impact = assess_impact( $config, $pending );

Rates one pending revision and returns its C<impact.json> data. For a revision
whose diff was too large to review, the rating goes by the description and
commits (see L<Perl5Scanner::Review::FollowUp/write_missing_pr_markdown>).

=cut

sub assess_impact ( $config, $pending ) {
    write_missing_pr_markdown( $config, $pending );
    return run_follow_up(
        $config, $pending->{dir},
        name        => "impact",
        done_status => "rated",
        prompt => fill_prompt( $config->{impact_prompt}, checkout_dir => $config->{checkout_dir} ),
        schema => \%answer_schema,
        parse  => \&parse_impact,
    );
}

=head2 parse_impact

    my ( $rating, $error ) = parse_impact( $result->{structured_output} );

Checks that in Claude's decoded answer C<impact> is a whole number from 0 to 10
and C<reason> a string. Returns C<impact> and C<reason> as a hashref, or undef
and an error message.

=cut

sub parse_impact ($data) {
    return ( undef, "no structured answer" ) if ref $data ne "HASH";
    my ( $impact, $reason ) = $data->@{qw( impact reason )};
    return ( undef, "impact is not a whole number from 0 to 10" )
      if ref( $impact // [] )
      or $impact !~ /\A(?:10|\d)\z/;
    return ( undef, "reason is not a string" ) if ref( $reason // [] );
    return { impact => 0 + $impact, reason => $reason };
}

1;
