package Perl5Scanner::Review::Platforms;
use strictures 2;
use experimental qw( signatures postderef );

use Exporter 'import';
use Perl5Scanner::Review 'fill_prompt';
use Perl5Scanner::Review::FollowUp qw( pending_follow_ups run_follow_up write_missing_pr_markdown );

our @EXPORT_OK = qw( pending_platforms tag_platforms parse_platforms @platform_tags );

=head1 NAME

Perl5Scanner::Review::Platforms - tag a pull request with the platforms it is about

=head1 SYNOPSIS

    my ($pending) = pending_platforms($config);
    my $tags = tag_platforms( $config, $pending );

Once a revision has its review, Claude Code tags it with the platforms that the
change is limited to, C<all> if it isn't, and the platforms it might break
although it doesn't target them. This is a follow-up (see
L<Perl5Scanner::Review::FollowUp>) that adds C<platforms>, C<at_risk> and
C<reason> to its record, C<platforms.json>.

C<@platform_tags> lists the tags in the order in which pages show them.

=cut

our @platform_tags = qw( all unix linux macos bsd solaris aix hpux haiku android windows cygwin
  vms zos msvc mingw gcc clang other );
my %known = map +( $_ => 1 ), @platform_tags;

my %answer_schema = (
    type       => "object",
    required   => [qw( platforms at_risk reason )],
    properties => {
        platforms => {
            type     => "array",
            minItems => 1,
            items    => { type => "string", enum => \@platform_tags },
        },
        at_risk => { type => "array", items => { type => "string", enum => \@platform_tags } },
        reason  => { type => "string" },
    },
);

=head2 pending_platforms

Returns the reviewed revisions that still need platform tags, newest pull
request first, each as a hashref with C<dir> and C<number>. In scalar context,
returns how many there are.

=cut

sub pending_platforms ($config) { pending_follow_ups( $config, "platforms", "tagged" ) }

=head2 tag_platforms

    my $tags = tag_platforms( $config, $pending );

Tags one pending revision and returns its C<platforms.json> data. For a revision
whose diff was too large to review, the tags go by the description and commits
(see L<Perl5Scanner::Review::FollowUp/write_missing_pr_markdown>).

=cut

sub tag_platforms ( $config, $pending ) {
    write_missing_pr_markdown( $config, $pending );
    return run_follow_up(
        $config, $pending->{dir},
        name        => "platforms",
        done_status => "tagged",
        prompt      =>
          fill_prompt( $config->{platform_prompt}, checkout_dir => $config->{checkout_dir} ),
        schema => \%answer_schema,
        parse  => \&parse_platforms,
    );
}

=head2 parse_platforms

    my ( $tags, $error ) = parse_platforms( $result->{structured_output} );

Checks that in Claude's decoded answer C<platforms> is a non-empty list of known
tags, C<at_risk> a list of known tags and C<reason> a string. Returns them as a
hashref, or undef and an error message. The lists come back without duplicates
and in the order of C<@platform_tags>. C<platforms> loses C<all> when it names
other tags too, and C<at_risk> loses C<all> and the tags in C<platforms>.

=cut

sub parse_platforms ($data) {
    return ( undef, "no structured answer" ) if ref $data ne "HASH";
    my ( $platforms, $at_risk, $reason ) = $data->@{qw( platforms at_risk reason )};
    return ( undef, "platforms is not a non-empty list of known tags" )
      if not known_tags($platforms)
      or not $platforms->@*;
    return ( undef, "at_risk is not a list of known tags" ) if not known_tags($at_risk);
    return ( undef, "reason is not a string" )              if ref( $reason // [] );
    my %targeted = map +( $_ => 1 ), $platforms->@*;
    delete $targeted{all} if keys %targeted > 1;
    my %risky = map +( $_ => 1 ), grep !$targeted{$_}, $at_risk->@*;
    delete $risky{all};
    return {
        platforms => [ grep $targeted{$_}, @platform_tags ],
        at_risk   => [ grep $risky{$_},    @platform_tags ],
        reason    => $reason,
    };
}

sub known_tags ($list) { ref $list eq "ARRAY" and not grep !$known{ $_ // "" }, $list->@* }

1;
