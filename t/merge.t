# Tests Perl5Scanner::Review::Merge, which combines the two reviews of a revision
# into one, with a fake claude command.

use Test2::V0;
use strictures 2;
use utf8;
use experimental qw( signatures postderef );

use FindBin;
use lib "$FindBin::Bin/../lib";
use Cpanel::JSON::XS 'encode_json';
use Path::Tiny 'tempdir';
use Perl5Scanner::Files qw( load_config read_json write_json );
use Perl5Scanner::Review::Merge qw( pending_merges merge_reviews parse_merge shown_review );

my $bin = tempdir;
$bin->child("claude")->spew_raw(<<~'END');
    #!/usr/bin/perl
    use strict;
    use warnings;
    if ( "@ARGV" eq "--version" ) { print "9.9.9 (Claude Code)\n"; exit }
    exit 3 if $ENV{FAKE_CLAUDE_FAIL};
    open my $args, ">", "args.txt" or die;
    print $args join( "\n", @ARGV ), "\n";
    print qq({"type":"result","is_error":false,"structured_output":$ENV{FAKE_CLAUDE_ANSWER},)
      . qq("total_cost_usd":0.4,"modelUsage":{"claude-opus-5-5":{"outputTokens":90}}}\n);
    END
$bin->child("claude")->chmod(0755);

sub entry ( $status, $sources, $text = "T" ) {
    return {
        sources  => $sources,
        status   => $status,
        reason   => "R",
        category => "code",
        severity => "med",
        text     => $text
    };
}

sub answer (@entries) { +{ summary => "S", verdict => "V", findings => \@entries } }

sub shown ( $checked, $text = "T" )    #
{ +{ category => "code", severity => "med", text => $text, checked => $checked } }

local $ENV{PATH} = "$bin:$ENV{PATH}";
local $ENV{FAKE_CLAUDE_ANSWER} =
  encode_json answer( entry( confirmed => [qw( A1 B1 )], "Both found it." ),
    entry( refuted => ["A2"], "" ) );

my $first = {
    summary  => "First",
    verdict  => "V1",
    findings => [
        { category => "code", severity => "med", text => "Wrong “quotes”." },
        { category => "test", severity => "low", text => "No test." },
    ]
};
my $second = {
    summary  => "Second",
    verdict  => "V2",
    findings => [ { category => "code", severity => "high", text => "The quotes are wrong." } ]
};

sub add_reviews ( $dir, $number, %second ) {
    my $revision = $dir->child( reviews => $number, "head$number" );
    $revision->mkpath;
    write_json( $revision->child("review.json"), $first );
    write_json( $revision->child("second.json"), \%second ) if %second;
    return $revision;
}

sub config_in ($dir) {
    my $prompt = $dir->child("merge-prompt.md");
    $prompt->spew_utf8("Merge at {{blead_sha}}:\n\n{{reports}}");
    write_json( $dir->child("blead.json"), { sha => "bleadsha" } );
    my $config_file = $dir->child("config.json");
    write_json( $config_file,
        { state_dir => "$dir", merge_prompt => "$prompt", claude_settings => "/settings.json" } );
    return load_config($config_file);
}

subtest "revisions with two reviews wait for the merge, newest first" => sub {
    my $dir = tempdir;
    add_reviews( $dir, 3,  status => "reviewed", $second->%* );
    add_reviews( $dir, 20, status => "reviewed", $second->%* );
    add_reviews( $dir, 7,  status => "failed" );
    add_reviews( $dir, 8 );
    my $config = config_in($dir);
    is [ map $_->{number}, pending_merges($config) ], [ 20, 3 ];
    is scalar pending_merges($config), 2, "in scalar context, how many";
};

subtest "merging gives Claude both reports and publishes its answer" => sub {
    my $dir      = tempdir;
    my $revision = add_reviews( $dir, 3, status => "reviewed", $second->%* );
    my $config   = config_in($dir);
    is shown_review($revision), $first, "the first review is shown until then";
    my $merged = merge_reviews( $config, pending_merges($config) );
    is [ $merged->@{qw( status cost_usd attempts )} ], [ "merged", 0.4, 1 ];
    is [ $merged->@{qw( model effort model_id claude_code_version )} ],
      [ "claude-opus-5-5", "medium", "claude-opus-5-5", "9.9.9" ],
      "its record says what it was done with";
    is read_json( $revision->child("merge.json") ), $merged;
    is shown_review($revision),
      { summary => "S", verdict => "V", findings => [ shown( 1, "Both found it." ) ] };
    is read_json( $revision->child("review.json") ), $first, "the first review stays unchanged";
    my $args = $revision->child("args.txt")->slurp_utf8;
    like $args, qr/^\QMerge at bleadsha:\E$/m, "with the merge prompt";
    like $args, qr/
        ^\#\ Report\ A\n\n
        \#\#\ A1\ \(code,\ med\)\n\nWrong\ “quotes”\.\n\n
        \#\#\ A2\ \(test,\ low\)\n\nNo\ test\.\n\n
        \#\ Report\ B\n\n
        \#\#\ B1\ \(code,\ high\)\n\nThe\ quotes\ are\ wrong\.\n
    /mx, "labelled findings in UTF-8";
    like $args, qr/^--json-schema\n\{.*"sources"/m, "and a schema for the answer";
    is [ pending_merges($config) ], [], "and isn't merged again";
};

subtest "a review without findings is named as such" => sub {
    my $dir      = tempdir;
    my $revision = add_reviews( $dir, 3, status => "reviewed", $second->%*, findings => [] );
    my $config   = config_in($dir);
    merge_reviews( $config, pending_merges($config) );
    like $revision->child("args.txt")->slurp_utf8, qr/^# Report B\n\nNo findings\.\n/m;
};

subtest "a failed merge is retried until the attempts run out" => sub {
    my $dir      = tempdir;
    my $revision = add_reviews( $dir, 3, status => "reviewed", $second->%* );
    my $config   = config_in($dir);
    local $ENV{FAKE_CLAUDE_FAIL} = 1;
    is [ merge_reviews( $config, pending_merges($config) )->@{qw( status exit_code )} ],
      [ "failed", 3 ];
    is scalar pending_merges($config), 1;
    merge_reviews( $config, pending_merges($config) );
    is scalar pending_merges($config), 0;
    is shown_review($revision), $first, "and the first review stays the shown one";
};

subtest "refuted findings and those that ask for nothing are left out" => sub {
    my $answer = answer(
        entry( confirmed => ["A1"] ),
        entry( refuted   => ["A2"], "" ),
        entry( corrected => ["B1"] ),
        entry( no_action => ["B2"], "" ),
        entry( unsettled => ["B3"] ),
    );
    is [ parse_merge( $answer, qw( A1 A2 B1 B2 B3 ) ) ],
      [ { summary => "S", verdict => "V", findings => [ shown(1), shown(1), shown(0) ] } ],
      "and findings that Claude couldn't settle aren't marked as checked";
};

subtest "parse_merge rejects an answer that skips a finding" => sub {
    is [ parse_merge( answer( entry( confirmed => ["A1"] ) ), qw( A1 A2 B1 ) ) ],
      [ undef, "no decision about A2 B1" ];
};

subtest "parse_merge rejects an unknown source" => sub {
    is [ parse_merge( answer( entry( confirmed => [qw( A1 C1 )] ) ), "A1" ) ],
      [ undef, "unknown sources: C1" ];
};

subtest "parse_merge rejects an unknown status" => sub {
    is [ parse_merge( answer( entry( maybe => ["A1"] ) ), "A1" ) ], [ undef, "unknown status" ];
};

subtest "parse_merge rejects a kept finding without text" => sub {
    is [ parse_merge( answer( entry( confirmed => ["A1"], "" ) ), "A1" ) ],
      [ undef, "a finding has no text" ];
};

subtest "parse_merge rejects sources that are not a list" => sub {
    is [ parse_merge( answer( entry( confirmed => "A1" ) ), "A1" ) ],
      [ undef, "the sources of a finding are not a list" ];
};

subtest "parse_merge rejects a missing answer" => sub {
    is [ parse_merge( undef, "A1" ) ], [ undef, "no structured answer" ];
};

subtest "parse_merge rejects missing findings" => sub {
    is [ parse_merge( { summary => "S", verdict => "V" }, "A1" ) ],
      [ undef, "findings is not a list" ];
};

subtest "parse_merge rejects a missing verdict" => sub {
    is [ parse_merge( { summary => "S", findings => [ entry( confirmed => ["A1"] ) ] }, "A1" ) ],
      [ undef, "verdict is not a string" ];
};

done_testing;
