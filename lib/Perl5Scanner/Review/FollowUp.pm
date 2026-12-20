package Perl5Scanner::Review::FollowUp;
use strictures 2;
use experimental qw( signatures postderef );

use Exporter 'import';
use Feature::Compat::Try;
use Cpanel::JSON::XS qw( decode_json encode_json );
use Encode 'encode_utf8';
use Path::Tiny 'path';
use Perl5Scanner::Files qw( read_json write_json now_iso );
use Perl5Scanner::Review qw( run_in_dir main_model pr_markdown );

our @EXPORT_OK = qw( pending_follow_ups run_follow_up write_missing_pr_markdown );

=head1 NAME

Perl5Scanner::Review::FollowUp - Claude Code runs that work on a finished review

=head1 SYNOPSIS

    my @pending = pending_follow_ups( $config, "impact", "rated" );
    my $record = run_follow_up( $config, $pending[0]{dir}, %run );

A follow-up runs in the review's directory, with the review's settings, and
records its attempts, status, cost, errors and result in C<E<lt>nameE<gt>.json>
there. C<E<lt>nameE<gt>-claude.json> keeps the raw output.

=head2 pending_follow_ups

Returns the reviewed revisions whose record for the given follow-up doesn't have
the given status yet and has attempts left, newest pull request first, each as a
hashref with C<dir> and C<number>. In scalar context, returns how many there are.

=cut

sub pending_follow_ups ( $config, $name, $done_status ) {
    my $reviews = path( $config->{state_dir} )->child("reviews");
    my @pending = map +{ dir => $_, number => $_->parent->basename },
      grep needs_follow_up( $config, $_, $name, $done_status ), map $_->children,
      grep -d, $reviews->exists ? $reviews->children : ();
    @pending = sort { $b->{number} <=> $a->{number} } @pending;
    return @pending;
}

sub needs_follow_up ( $config, $dir, $name, $done_status ) {
    return 0 if not $dir->child("review.json")->exists;
    my $record = read_json( $dir->child("$name.json"), {} );
    return 0 if ( $record->{status} // "" ) eq $done_status;
    return ( $record->{attempts} // 0 ) < $config->{review_attempts};
}

=head2 run_follow_up

    my $record = run_follow_up(
        $config, $dir,
        name        => "impact",
        done_status => "rated",
        prompt      => $prompt,
        schema      => \%answer_schema,
        parse       => \&parse_impact,
    );

Makes one attempt and returns the record. C<parse> gets Claude's decoded answer
and returns the fields to add to the record, or undef and an error message. A
successful record also gets the time, here as C<rated_at>. With C<run_dir>, Claude
runs in that directory instead of the review's.

=cut

sub run_follow_up ( $config, $dir, %run ) {
    my $file   = $dir->child("$run{name}.json");
    my $record = read_json( $file, {} );
    $record->{attempts}++;
    $record->@{qw( status last_attempt_at )} = ( "running", now_iso() );
    write_json( $file, $record );
    my $output = $dir->child("$run{name}-claude.json");
    my $exit   = run_in_dir(
        $run{run_dir} // $dir, $output, "timeout", $config->{review_timeout}, "claude", "-p",
        encode_utf8( $run{prompt} ),
        "--model"         => $config->{model},
        "--output-format" => "json",
        "--settings"      => $config->{claude_settings},
        "--mcp-config"    => $config->{claude_mcp_config},
        "--json-schema"   => encode_json( $run{schema} ),
        "--strict-mcp-config",
    );
    record_answer( $record, $exit, $output, %run );
    write_json( $file, $record );
    return $record;
}

sub record_answer ( $record, $exit, $output, %run ) {
    my $result = {};
    try { $result = decode_json( $output->slurp_raw ) }
    catch ($error) { $record->{error} = "unreadable Claude Code output: $error" }
    $record->{exit_code} = $exit;
    $record->{cost_usd}  = $result->{total_cost_usd};
    $record->{model_id}  = main_model( $result->{modelUsage} // {} );
    $record->{status}    = "failed";
    return if $exit or $result->{is_error};
    my ( $fields, $error ) = $run{parse}->( $result->{structured_output} );
    if ($error) { $record->{error} = $error; return }
    my $done_status = $run{done_status};
    $record->%* =
      ( $record->%*, $fields->%*, status => $done_status, "${done_status}_at" => now_iso() );
    delete $record->{error};
    return;
}

=head2 write_missing_pr_markdown

    write_missing_pr_markdown( $config, $pending );

For a revision whose diff was too large to review, writes the C<pr.md> that the
review skipped, so that a follow-up can go by the description and commits.

=cut

sub write_missing_pr_markdown ( $config, $pending ) {
    my ( $dir, $number ) = $pending->@{qw( dir number )};
    return if $dir->child("pr.md")->exists;
    my $pull = path( $config->{state_dir} )->child( queue => $number, $dir->basename, "pr.json" );
    $dir->child("pr.md")->spew_utf8( pr_markdown( read_json($pull) ) );
    return;
}

1;
