package Perl5Scanner::Review::Impact;
use strictures 2;
use experimental qw( signatures postderef );

use Exporter 'import';
use Feature::Compat::Try;
use Cpanel::JSON::XS qw( decode_json encode_json );
use Path::Tiny 'path';
use Perl5Scanner::Files qw( read_json write_json now_iso );
use Perl5Scanner::Review qw( pr_markdown fill_prompt run_in_dir main_model );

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

Once a revision has its review, Claude Code runs a second time in the review's
directory, with the same settings but the impact prompt, and rates from 0 to 10
how much end users of Perl would care about the pull request. C<impact.json> in
that directory records the attempts, status, cost and errors, and once a run
succeeded C<impact> and C<reason>; C<impact-claude.json> keeps the raw output.

=head2 pending_impacts

Returns the reviewed revisions that still need an impact rating, newest pull
request first, each as a hashref with C<dir> and C<number>. In scalar context,
returns how many there are.

=cut

sub pending_impacts ($config) {
    my $reviews = path( $config->{state_dir} )->child("reviews");
    my @pending = map +{ dir => $_, number => $_->parent->basename },
      grep needs_impact( $config, $_ ), map $_->children,
      grep -d, $reviews->exists ? $reviews->children : ();
    @pending = sort { $b->{number} <=> $a->{number} } @pending;
    return @pending;
}

sub needs_impact ( $config, $dir ) {
    return 0 if not $dir->child("review.json")->exists;
    my $impact = read_json( $dir->child("impact.json"), {} );
    return ( not defined $impact->{impact}
          and ( $impact->{attempts} // 0 ) < $config->{review_attempts} );
}

=head2 assess_impact

    my $impact = assess_impact( $config, $pending );

Rates one pending revision and returns its C<impact.json> data. For a revision
whose diff was too large to review, it writes the C<pr.md> that the review
skipped, so that the rating can go by the description and commits.

=cut

sub assess_impact ( $config, $pending ) {
    my ( $dir, $number ) = $pending->@{qw( dir number )};
    my $file   = $dir->child("impact.json");
    my $impact = read_json( $file, {} );
    $impact->{attempts}++;
    $impact->@{qw( status last_attempt_at )} = ( "running", now_iso() );
    write_json( $file, $impact );
    $dir->child("pr.md")
      ->spew_utf8( pr_markdown( read_json( queued_pull( $config, $dir, $number ) ) ) )
      if not $dir->child("pr.md")->exists;
    my $output = $dir->child("impact-claude.json");
    my $exit   = run_in_dir(
        $dir, $output, "timeout", $config->{review_timeout}, "claude", "-p",
        fill_prompt( $config->{impact_prompt}, checkout_dir => $config->{checkout_dir} ),
        "--model"         => $config->{model},
        "--output-format" => "json",
        "--settings"      => $config->{claude_settings},
        "--json-schema"   => encode_json( \%answer_schema ),
    );
    record_impact( $impact, $exit, $output );
    write_json( $file, $impact );
    return $impact;
}

sub queued_pull ( $config, $dir, $number )    #
{ path( $config->{state_dir} )->child( queue => $number, $dir->basename, "pr.json" ) }

sub record_impact ( $impact, $exit, $output ) {
    my $result = {};
    try { $result = decode_json( $output->slurp_raw ) }
    catch ($error) { $impact->{error} = "unreadable Claude Code output: $error" }
    $impact->{exit_code} = $exit;
    $impact->{cost_usd}  = $result->{total_cost_usd};
    $impact->{model_id}  = main_model( $result->{modelUsage} // {} );
    $impact->{status}    = "failed";
    return if $exit or $result->{is_error};
    my ( $rating, $error ) = parse_impact( $result->{structured_output} );
    if ($error) { $impact->{error} = $error; return }
    $impact->%* = ( $impact->%*, $rating->%*, status => "rated", rated_at => now_iso() );
    delete $impact->{error};
    return;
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
