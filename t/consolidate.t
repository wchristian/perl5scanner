# Tests Perl5Scanner::Review::Consolidate, which keeps the findings of the previous
# head's report that a push didn't fix, with a fake claude command.

use Test2::V0;
use strictures 2;
use utf8;
use experimental qw( signatures postderef );

use FindBin;
use lib "$FindBin::Bin/../lib";
use Cpanel::JSON::XS 'encode_json';
use Path::Tiny 'tempdir';
use Perl5Scanner::Files qw( load_config read_json write_json );
use Perl5Scanner::Review::Merge 'shown_review';
use Perl5Scanner::Review::Consolidate
  qw( pending_consolidations consolidate_reviews parse_consolidation );

my $bin = tempdir;
$bin->child("claude")->spew_raw(<<~'END');
    #!/usr/bin/perl
    use strict;
    use warnings;
    if ( "@ARGV" eq "--version" ) { print "9.9.9 (Claude Code)\n"; exit }
    exit 3 if $ENV{FAKE_CLAUDE_FAIL};
    open my $log, ">", $ENV{FAKE_CLAUDE_LOG} or die;
    print $log join( " ", sort glob "*" ), "\n", join( "\n", @ARGV ), "\n";
    print qq({"type":"result","is_error":false,"structured_output":$ENV{FAKE_CLAUDE_ANSWER},)
      . qq("total_cost_usd":0.3,"modelUsage":{"claude-opus-5-5":{"outputTokens":90}}}\n);
    END
$bin->child("claude")->chmod(0755);
local $ENV{PATH} = "$bin:$ENV{PATH}";

sub finding ( $severity, $text, $checked = 1 )    #
{ +{ category => "code", severity => $severity, text => $text, checked => $checked } }

sub entry ( $label, $status, %fields ) {
    return {
        label    => $label,
        status   => $status,
        same_as  => [],
        reason   => "R",
        category => "code",
        severity => "med",
        text     => "",
        %fields,
    };
}

sub answer (@entries) { +{ verdict => "V", previous => \@entries } }

my $new = {
    summary  => "New summary",
    verdict  => "New verdict",
    findings => [ finding( high => "A “new” bug." ), finding( low => "A typo." ) ],
};
my $old_findings = [ finding( med => "An old bug." ), finding( low => "Fixed since." ) ];
my $old          = { summary => "Old", verdict => "Old verdict", findings => $old_findings };

# Adds a reviewed head of a pull request, reviewed on the given day of December, with
# the given merged review, if any.
sub add_head ( $dir, $number, $sha, $day, $merged = undef ) {
    my $revision = $dir->child( reviews => $number, $sha );
    $revision->mkpath;
    $revision->child($_)->spew_raw("$_ of $sha") for qw( pr.md pr.diff );
    write_json( $revision->child("meta.json"), { reviewed_at => "2026-12-0${day}T00:00:00Z" } );
    write_json( $revision->child("review.json"),
        { summary => "S", verdict => "V", findings => [] } );
    write_json( $revision->child("merge.json"), { status => "merged", $merged->%* } ) if $merged;
    return $revision;
}

sub set_states ( $dir, %state )    #
{ write_json( $dir->child("prs.json"), { map +( $_ => { state => $state{$_} } ), keys %state } ) }

sub add_revisions ($dir) {
    my $previous = add_head( $dir, 3, oldsha => 1, $old );
    my $revision = add_head( $dir, 3, newsha => 2, $new );
    set_states( $dir, 3 => "open" );
    return ( $revision, $previous );
}

sub config_in ($dir) {
    my $prompt = $dir->child("consolidate-prompt.md");
    $prompt->spew_utf8("Consolidate {{previous_sha}} at {{blead_sha}}:\n\n{{reports}}");
    write_json( $dir->child("blead.json"), { sha => "bleadsha" } );
    my $config_file = $dir->child("config.json");
    write_json(
        $config_file,
        {
            state_dir          => "$dir",
            consolidate_prompt => "$prompt",
            claude_settings    => "/settings.json"
        }
    );
    return load_config($config_file);
}

subtest "the newest merged head of an open pull request waits, newest pull request first" => sub {
    my $dir = tempdir;
    add_head( $dir, 3,  first  => 1, $old );
    add_head( $dir, 3,  second => 2, $old );
    add_head( $dir, 3,  third  => 3, $new );
    add_head( $dir, 20, old20  => 1, $old );
    add_head( $dir, 20, new20  => 2, $new );
    set_states( $dir, 3 => "open", 20 => "open" );
    my $config = config_in($dir);
    is [
        map [ $_->{number}, $_->{dir}->basename, $_->{previous}->basename ],
        pending_consolidations($config)
      ],
      [ [ 20, "new20", "old20" ], [ 3, "third", "second" ] ],
      "each with the head reviewed before it";
    is scalar pending_consolidations($config), 2, "in scalar context, how many";
};

subtest "closed pull requests, first heads and unmerged heads aren't consolidated" => sub {
    my $dir = tempdir;
    add_head( $dir, 4, old4 => 1, $old );
    add_head( $dir, 4, new4 => 2, $new );
    add_head( $dir, 5, old5 => 1, $old );
    add_head( $dir, 5, new5 => 2 );
    add_head( $dir, 6, new6 => 1, $new );
    set_states( $dir, 4 => "closed", 5 => "open", 6 => "open" );
    is [ pending_consolidations( config_in($dir) ) ], [];
};

subtest "a head whose previous report has no findings isn't consolidated" => sub {
    my $dir = tempdir;
    add_head( $dir, 7, old7 => 1, { $old->%*, findings => [] } );
    add_head( $dir, 7, new7 => 2, $new );
    set_states( $dir, 7 => "open" );
    is [ pending_consolidations( config_in($dir) ) ], [];
};

subtest "consolidating adds the previous findings that are still there to the new ones" => sub {
    my $dir = tempdir;
    my ( $revision, $previous ) = add_revisions($dir);
    my $config = config_in($dir);
    my $log    = $dir->child("claude.log");
    local $ENV{FAKE_CLAUDE_LOG}    = "$log";
    local $ENV{FAKE_CLAUDE_ANSWER} = encode_json answer(
        entry( P1 => "confirmed", text => "An old bug, still there." ),
        entry( P2 => "fixed" ),
    );
    is shown_review($revision), $new, "the merged review is shown until then";
    my $record = consolidate_reviews( $config, pending_consolidations($config) );
    is [ $record->@{qw( status cost_usd attempts )} ], [ "consolidated", 0.3, 1 ];
    is [ $record->@{qw( model effort model_id claude_code_version )} ],
      [ "claude-opus-5-5", "medium", "claude-opus-5-5", "9.9.9" ],
      "its record says what it was done with";
    is read_json( $revision->child("consolidate.json") ), $record;
    is $record->{summary}, "New summary", "with the new review's summary";
    is $record->{verdict}, "V",           "and Claude's verdict";
    is $record->{findings},
      [
        finding( high => "A “new” bug." ),
        finding( med  => "An old bug, still there." ),
        finding( low  => "A typo." )
      ],
      "the new review's findings and the kept one, the most severe first";
    my ( $files, $args ) = split /\n/, $log->slurp_utf8, 2;
    is $files, "pr.diff pr.md previous.diff", "Claude sees both diffs";
    like $args, qr/^\QConsolidate oldsha at bleadsha:\E$/m, "with the consolidation prompt";
    like $args, qr/
        ^\#\ Report\ N\n\n
        \#\#\ N1\ \(code,\ high\)\n\nA\ “new”\ bug\.\n\n
        \#\#\ N2\ \(code,\ low\)\n\nA\ typo\.\n\n
        \#\ Report\ P\n\n
        \#\#\ P1\ \(code,\ med\)\n\nAn\ old\ bug\.\n\n
        \#\#\ P2\ \(code,\ low\)\n\nFixed\ since\.\n
    /mx, "and both reports, labelled";
    is [ grep -d, $revision->children ], [], "the copies of the files are gone";
    is read_json( $revision->child("merge.json") ), { status => "merged", $new->%* },
      "the merged review stays unchanged";
    is shown_review($revision), { $record->%{qw( summary verdict findings )} },
      "the consolidated review is shown";
    is [ pending_consolidations($config) ], [], "and it isn't consolidated again";
};

subtest "a failed consolidation is retried until the attempts run out" => sub {
    my $dir        = tempdir;
    my ($revision) = add_revisions($dir);
    my $config     = config_in($dir);
    local $ENV{FAKE_CLAUDE_FAIL} = 1;
    is [ consolidate_reviews( $config, pending_consolidations($config) )->@{qw( status exit_code )}
      ],
      [ "failed", 3 ];
    is scalar pending_consolidations($config), 1;
    consolidate_reviews( $config, pending_consolidations($config) );
    is scalar pending_consolidations($config), 0;
    is shown_review($revision), $new, "and the merged review stays the shown one";
};

subtest "previous findings that are matched, fixed, wrong or ask for nothing are left out" => sub {
    my $answer = answer(
        entry( P1 => "matched", same_as => ["N1"] ),
        entry( P2 => "fixed" ),
        entry( P3 => "refuted" ),
        entry( P4 => "no_action" ),
        entry( P5 => "corrected", text => "Corrected." ),
        entry( P6 => "unsettled", text => "Unsettled." ),
    );
    is [ parse_consolidation( $answer, $new, ( $old_findings->[0] ) x 6 ) ],
      [
        {
            summary  => "New summary",
            verdict  => "V",
            findings => [
                finding( high => "A “new” bug." ),
                finding( med  => "Corrected." ),
                finding( med  => "Unsettled.", 0 ),
                finding( low  => "A typo." ),
            ]
        }
      ],
      "and kept findings that Claude couldn't settle aren't marked as checked";
};

subtest "parse_consolidation rejects an answer that skips a previous finding" => sub {
    is [ parse_consolidation( answer( entry( P1 => "fixed" ) ), $new, $old_findings->@* ) ],
      [ undef, "no decision about P2" ];
};

subtest "parse_consolidation rejects a previous finding decided twice" => sub {
    my $answer = answer( entry( P1 => "fixed" ), entry( P1 => "refuted" ) );
    is [ parse_consolidation( $answer, $new, $old_findings->[0] ) ],
      [ undef, "unknown or repeated labels" ];
};

subtest "parse_consolidation rejects a match with an unknown new finding" => sub {
    my $answer = answer( entry( P1 => "matched", same_as => ["N3"] ) );
    is [ parse_consolidation( $answer, $new, $old_findings->[0] ) ],
      [ undef, "a matched finding names no new finding" ];
};

subtest "parse_consolidation rejects a match without a new finding" => sub {
    is [ parse_consolidation( answer( entry( P1 => "matched" ) ), $new, $old_findings->[0] ) ],
      [ undef, "a matched finding names no new finding" ];
};

subtest "parse_consolidation rejects a kept finding without text" => sub {
    is [ parse_consolidation( answer( entry( P1 => "confirmed" ) ), $new, $old_findings->[0] ) ],
      [ undef, "a kept finding has no text" ];
};

subtest "parse_consolidation rejects an unknown status" => sub {
    is [ parse_consolidation( answer( entry( P1 => "maybe" ) ), $new, $old_findings->[0] ) ],
      [ undef, "unknown status" ];
};

subtest "parse_consolidation rejects a missing answer" => sub {
    is [ parse_consolidation( undef, $new, $old_findings->[0] ) ],
      [ undef, "no structured answer" ];
};

subtest "parse_consolidation rejects a missing verdict" => sub {
    is [ parse_consolidation( { previous => [] }, $new ) ], [ undef, "verdict is not a string" ];
};

subtest "consolidating also shows Claude the issues that the pull request fixes or mentions" =>
  sub {
    my $dir = tempdir;
    my ($revision) = add_revisions($dir);
    $revision->child("issues.md")->spew_raw("issues.md of newsha");
    my $log = $dir->child("claude.log");
    local $ENV{FAKE_CLAUDE_LOG} = "$log";
    local $ENV{FAKE_CLAUDE_ANSWER} =
      encode_json answer( entry( P1 => "fixed" ), entry( P2 => "fixed" ) );
    my $config = config_in($dir);
    consolidate_reviews( $config, pending_consolidations($config) );
    is +( split /\n/, $log->slurp_utf8 )[0], "issues.md pr.diff pr.md previous.diff";
  };

done_testing;
