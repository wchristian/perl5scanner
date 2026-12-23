use Test2::V0;
use strictures 2;
use experimental qw( signatures postderef );

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../lib";
use Digest::SHA 'sha256_base64';
use Encode 'encode_utf8';
use POSIX ();
use Path::Tiny 'tempdir';
use Perl5Scanner::Files qw( load_config read_json write_json );
use Perl5Scanner::Render qw( markdown_html count_findings render_all );

subtest "Markdown rendering drops raw HTML and unsafe links" => sub {
    is markdown_html("<script>alert(1)</script>\n"), "<!-- raw HTML omitted -->\n";
    unlike markdown_html("a <img src=x onerror=alert(1)> b\n"), qr/<img/;
    unlike markdown_html("[x](javascript:alert(1))\n"),         qr/javascript:/;
    like markdown_html("`<b>`\n"),                              qr/&lt;b&gt;/;
};

sub finding ( $category, $severity, $text ) {
    +{ category => $category, severity => $severity, text => $text };
}

my $review = {
    summary  => "Adds a thing.",
    verdict  => "Needs work.",
    findings => [
        finding( stopper     => high => "It breaks the build." ),
        finding( code        => med  => "One." ),
        finding( code        => low  => "Two." ),
        finding( contributor => low  => "Add yourself to AUTHORS." ),
    ],
};

subtest "findings are counted per category" => sub {
    is count_findings($review),
      { stopper => 1, code => 2, test => 0, doc => 0, comment => 0, contributor => 1 };
};

sub add_review ( $dir, $number, $sha, $reviewed_at, $data ) {
    my $review_dir = $dir->child( reviews => $number, $sha );
    $review_dir->mkpath;
    write_json( $review_dir->child("review.json"), $data );
    write_json(
        $review_dir->child("meta.json"),
        {
            status              => "reviewed",
            reviewed_at         => $reviewed_at,
            model               => "claude-opus-5-6",
            effort              => "medium",
            code_commit         => "c0de",
            model_id            => "claude-opus-5-6",
            claude_code_version => "9.9.9",
            cost_usd            => 0.5,
        }
    );
    my $queue = $dir->child( queue => $number, $sha );
    $queue->mkpath;
    write_json(
        $queue->child("pr.json"),
        {
            author_name   => "Name $number",
            additions     => 10,
            deletions     => 2,
            changed_files => 1,
            created_at    => "2026-11-0${number}T08:00:00Z",
        }
    );
    return;
}

subtest "pages and the index" => sub {
    my $dir = tempdir;
    my $out = tempdir;
    write_json(
        $dir->child("prs.json"),
        {
            1 => {
                number => 1,
                title  => "Old <b>one</b>",
                author => "x",
                url    => "https://u/1",
                state  => "merged"
            },
            2 => {
                number => 2,
                title  => "New one",
                author => "y",
                url    => "https://u/2",
                state  => "open",
                draft  => 1,
            },
            3 => { number => 3, title => "Not reviewed", state => "open" },
        }
    );
    add_review( $dir, 1, "aaa", "2026-12-01T00:00:00Z", $review );
    write_json(
        $dir->child(qw( reviews 1 aaa impact.json )),
        {
            impact   => 8,
            reason   => "Fixes `<b>` for \"everyone\", in every program that prints bold text.",
            attempts => 1
        }
    );
    add_review(
        $dir, 2, "ccc",
        "2026-12-03T00:00:00Z",
        {
            summary  => "Second <script>evil()</script>",
            verdict  => "",
            findings => [ finding( test => med => "Has [a link](javascript:alert(1))." ) ],
        }
    );
    my $config_file = $dir->child("config.json");
    write_json( $config_file, { state_dir => "$dir", out_dir => "$out", repo_files() } );
    render_all( load_config($config_file) );

    my $prompt_page = $out->child("prompt.html")->slurp_utf8;
    like $prompt_page, qr/<p>You are reviewing a pull request to perl5/,
      "the prompt page shows the prompt as rendered Markdown";
    like $prompt_page, qr/&quot;Read\(\.\/pr\.md\)&quot;/,          "and the permissions, escaped";
    like $prompt_page, qr/--model claude-opus-5-6 --effort medium/, "and the model and effort";
    like $prompt_page, qr/<h2>The Merge<\/h2>.*<p>Two reviewers independently/s, "the merge prompt";
    like $prompt_page, qr/<h2>The Consolidation<\/h2>.*<p>A pull request to perl5, the Perl 5/s,
      "the consolidation prompt";
    like $prompt_page, qr/<h2>The Impact Rating<\/h2>.*<p>You are rating a pull request/s,
      "and the impact prompt";
    is [ $prompt_page =~ m{<a href="[^"]+/commits/main/([\w-]+\.md)">}g ],
      [qw( prompt.md merge-prompt.md consolidate-prompt.md impact-prompt.md platform-prompt.md )],
      "each with a link to its history";
    like $prompt_page, qr/<h2>The Platform Tags<\/h2>.*<p>You are tagging a pull request/s,
      "the platform prompt comes last";
    like $out->child("index.html")->slurp_utf8, qr{<a href="prompt.html">prompt page</a>},
      "the index links the prompt page";
    like $out->child(qw( pr 2.html ))->slurp_utf8, qr{<a href="\.\./prompt.html">},
      "report pages link it one level up";

    my $index = read_json( $out->child("index.json") );
    is [ map $_->{number}, $index->@* ], [ 2, 1 ], "newest pull request first";
    is [ $index->[0]->@{qw( head_sha author_name additions )} ], [ "ccc", "Name 2", 10 ];
    is [ $index->[0]->@{qw( model_id effort claude_code code_commit )} ],
      [ "claude-opus-5-6", "medium", "9.9.9", "c0de" ],
      "index.json says what the review was done with";
    is $index->[0]{created_at}, "2026-11-02T08:00:00Z",
      "index.json says when a pull request was opened";
    is [ $index->[1]->@{qw( show_stoppers state )} ], [ 1, "merged" ];
    is $index->[1]{counts}{code},                     2;
    is $index->[1]{merge_score}, 188, "the score weighs findings by category and severity";
    is $index->[0]{merge_score}, 17,  "and adds a little for the diff size";
    is [ $index->[1]->@{qw( impact impact_reason )} ],
      [ 8, "Fixes `<b>` for \"everyone\", in every program that prints bold text." ],
      "index.json has the impact rating";
    is $index->[0]{impact}, undef, "or nothing while there is none";

    my $page = $out->child(qw( pr 2.html ))->slurp_utf8;
    unlike $page, qr/<script>evil/, "LLM output can't add scripts";
    unlike $page, qr/javascript:/,  "LLM output can't add script links";
    like $page, qr/href="https:\/\/u\/2">pull request on GitHub/,
      "the GitHub link says where it goes";
    unlike $page, qr/id="open-only"/, "a report page has no open-only filter";
    like $page, qr{reviewed <time datetime="[^"]+">\d{4}-\d\d-\d\d \d\d:\d\d UTC</time>},
      "review times are machine-readable, with a readable fallback";
    like $page, qr{<section class="pr" id="pr2" [^>]*>\n<h2>#2 },
      "a report page shows its card open";

    my $index_html = $out->child("index.html")->slurp_utf8;
    like $index_html,
      qr/id="show-authors" multiple.*id="hide-authors" multiple.*id="open-only".*<table/s,
      "the author and open-only filters sit above the table";
    like $index_html, qr/<table class="summary">.*Show findings:.*<details class="pr"/s,
      "the finding filters above the cards";
    like $index_html, qr{<details class="pr" id="pr2" [^>]*>\n<summary><h2>#2 .*?</h2></summary>\n},
      "the index folds its cards to their title line";
    like $index_html,
      qr{<select id="hide-authors" [^>]*>\n<option value="x">\@x, Name 1 \(1\)</option>},
      "the author filters list each author with name and count";
    like $index_html, qr{\@x, Name 1 \(1\)</option>\n<option value="y">\@y, Name 2 \(1\)</option>},
      "sorted by login";
    like $index_html, qr{</table>\n<button [^>]*id="more" hidden>show more</button>\n},
      "a show-more button below the table, which the script shows when rows are cut off";
    like $index_html, qr{show more</button>\n<button [^>]*id="all-rows" hidden>show all</button>},
      "and a show-all button next to it";
    like $index_html,
      qr{contributor</button>\n<button type="button" id="to-bottom" hidden>jump to bottom</button>},
      "and a button that jumps to them, at the end of the filter row above the table";
    like $index_html, qr/<tr data-author="x" data-state="merged" /, "table rows name their author";
    like $index_html, qr/<tr [^>]*data-cats="stopper code contributor" /,
      "and the categories they have findings in";
    like $index_html, qr{Pull\ requests\ with:</strong>\n<button\ [^>]*data-all[^>]*>all</button>\n
      <button\ [^>]*data-hide="none"[^>]*>no\ findings</button>\n<button\ [^>]*data-hide="stopper"}x,
      "buttons filter pull requests by category, after a toggle for all of them";
    like $index_html, qr{data-hide="contributor" aria-pressed="false">.*<table class="summary">}s,
      "they start off and sit above the table";
    like $index_html, qr/<details class="pr" id="pr2" data-author="y"/, "and so do cards";
    like $index_html,
      qr{<tr data-author="y" data-state="open".*?<span class="state draft">draft</span>}s,
      "drafts are labelled as such, and still count as open for the filter";
    like $index_html,
      qr{<button type="button" class="hide-cat test" data-cat="test" aria-pressed="false">},
      "the finding filters are category buttons, like the table's";
    like $index_html, qr{<button type="button" data-all aria-pressed="true"[^>]*>all</button>},
      "one toggle turns all finding filters on or off";
    like $index_html,
      qr{<b>2</b>pull requests open on GitHub</span><span><b>1</b>of them reviewed</span>},
      "a row of key figures sits under the title, starting from GitHub's count";
    like $index_html, qr{of them reviewed</span><span><b>1</b>not reviewed yet</span>},
      "then the open ones without a review";
    like $index_html, qr{<b>1</b>reviewed, then merged or closed</span></p>},
      "and ending with the reviewed pull requests that are gone";
    like $index_html,
      qr/<strong>Coverage<\/strong> Every open pull request is reviewed, drafts included/,
      "the intro says which pull requests get reviewed";
    like $index_html,
qr{<strong>Cost</strong> .*The\s2 runs so far, .* come to about \$1, or\s\$0\.50 per pull request\.</p>}s,
      "the intro adds up what the runs would cost at API prices";
    like $out->child(qw( pr 2.html ))->slurp_utf8, qr{about \$1, or},
      "and so does every report page";
    like $index_html, qr{<noscript><style>\.controls \{ display: none; \}},
      "filters that need a script hide without one";
    like $index_html, qr/<section class="pipeline" id="pipeline">/,
      "the index has the pipeline panel";
    like $index_html, qr/connect-src 'self'/,          "the panel may load pipeline.json";
    like $index_html, qr/Old &lt;b&gt;one&lt;\/b&gt;/, "titles are escaped";
    like $index_html, qr/<a href="pr\/1\.html">report page<\/a>/, "the report link says what it is";
    like $index_html, qr{<div class="source">\s*<svg class="mark".*/perl5scanner/issues">Report}s,
      "the source box has the GitHub mark and links the issue tracker";
    like $index_html,
qr{data-platforms="[^"]*"><td class="n github"[^>]*><a href="https://u/1">#1&nbsp;&#8599;</a>},
      "the first column links the pull request on GitHub";
    like $index_html, qr/written by Claude Opus 5\.6 from/, "the header names the model";
    my ($cards) = $index_html =~ /(<details class="pr".*)/s;
    unlike $cards, qr/UTC<\/time> with|claude-opus-5-6\)|Claude Code 9|\$0\.50/,
      "cards leave the model, its version and the cost to the header and index.json";
    unlike $index_html, qr/No LLM posts/;
    like $index_html,
      qr{<a class="user" href="https://github.com/x">\@x</a> <span class="name">Name 1</span>},
      "authors are linked as \@login, with their name";
    like $index_html, qr{<td class="opened" data-sort="2026-11-02T08:00:00Z"><time },
      "the table says when a pull request was opened";
    like $index_html, qr{<th class="opened" aria-sort="descending">},
      "the table starts sorted by opening date, newest first";
    unlike $index_html, qr/Click a column/;
    like $index_html, qr{opened <time datetime="2026-11-02T08:00:00Z">}, "and so does its card";
    like $index_html,
      qr{"verdict">Needs work\.</p>\s*<p class="impact">.*?</p>\s*<ul class="findings">},
      "the verdict and the impact come before the findings";
    like $index_html, qr{<td class="n stop" data-sort="1"><span class="count stopper">1</span>},
      "show stoppers stand out in the table";
    like $index_html, qr{<td class="n zero" data-sort="0">}, "zero counts sort as numbers";
    like $index_html,
      qr{</span></td><td class="n score tinted close" data-sort="17" style="--badness: 1%">17</td>},
      "the table shows the score after the state, green and bold while it is low";
    like $index_html,
qr{data-sort="188" style="--badness: 71%">188</td><td class="n faded big-impact" data-sort="8" title="8/10: a large part of Perl users&#10;&#10;Fixes `&lt;b&gt;` for &quot;everyone&quot;, in every program that&#10;prints bold text\." style="--ink: 100%; --strength: 100%">8<span class="of">/10</span></td>},
"and the impact out of 10 after the score, with its band and the reason in short lines on hover";
    like $index_html, qr{from 0\s\(nobody would notice\) to 10 \(almost everyone would\)\.</p>},
      "the legend names both ends of the scale";
    like $index_html,
qr{title="how much Perl users would care, from 0 to 10:&#10;0: nobody would notice&#10;1&ndash;2: },
      "and so does the column head";
    like $index_html, qr{>17</td><td class="n zero" data-sort="-1">},
      "pull requests without a rating sort below 0";
    like $index_html,
qr{<p class="verdict">Needs work\.</p>\n<p class="impact"><strong>Impact 8/10, a large part of Perl users:</strong> Fixes <code>&lt;b&gt;</code> for &quot;everyone&quot;, in every program that prints bold text\.</p>\n},
      "the card shows the impact after the verdict";
    my @scripts = $index_html =~ m{<script>(.*?)</script>}gs;
    is scalar @scripts, 2, "the index has two scripts";
    like $scripts[0], qr/\A\/\*\*\n\* Tom Select v/, "Tom Select first, for the author filters";
    my ( $library, $own ) = map sha256_base64( encode_utf8($_) ), @scripts;
    like $index_html, qr/script-src 'sha256-\Q$library\E=' 'sha256-\Q$own\E='/,
      "both are allowed by their hash";
    is scalar( () = $page =~ m{<script>}g ), 1, "a report page has only its own script";
};

subtest "the header leaves out reports that no model wrote" => sub {
    my $dir = tempdir;
    my $out = tempdir;
    add_review( $dir, $_, "sha$_", "2026-12-01T00:00:00Z", $review ) for 3, 4;
    write_json( $dir->child(qw( reviews 4 sha4 meta.json )),
        { status => "too_large", reviewed_at => "2026-12-01T00:00:00Z", model => "opus" } );
    my $config_file = $dir->child("config.json");
    write_json( $config_file, { state_dir => "$dir", out_dir => "$out", repo_files() } );
    render_all( load_config($config_file) );
    like $out->child("index.html")->slurp_utf8,    qr/written by Claude Opus 5\.6 from/;
    like $out->child(qw( pr 4.html ))->slurp_utf8, qr/written by an LLM from/;
};

subtest "the merged review replaces the first one everywhere" => sub {
    my $dir = tempdir;
    my $out = tempdir;
    add_review( $dir, 3, "ddd", "2026-12-21T00:00:00Z", $review );
    write_json(
        $dir->child(qw( reviews 3 ddd merge.json )),
        {
            summary  => "Merged summary.",
            verdict  => "Fix the build first.",
            findings => [ finding( code => high => "Merged finding." ) ],
        }
    );
    my $config_file = $dir->child("config.json");
    write_json( $config_file, { state_dir => "$dir", out_dir => "$out", repo_files() } );
    render_all( load_config($config_file) );
    my $row = read_json( $out->child("index.json") )->[0];
    is [ $row->@{qw( summary verdict )} ], [ "Merged summary.", "Fix the build first." ];
    is $row->{counts}{code}, 1, "in the counts";
    my $page = $out->child(qw( pr 3.html ))->slurp_utf8;
    is [ $page =~ /<\/span>(One|Two|Merged finding)\./g ], ["Merged finding"], "and on the page";
};

subtest "findings that the filter dropped from an older review are left out everywhere" => sub {
    my $dir = tempdir;
    my $out = tempdir;
    add_review( $dir, 3, "ddd", "2026-12-01T00:00:00Z", $review );
    write_json( $dir->child(qw( reviews 3 ddd filter.json )),
        { dropped => [ { number => 3, reason => "R" } ], verdict => "Fix the build first." } );
    my $config_file = $dir->child("config.json");
    write_json( $config_file, { state_dir => "$dir", out_dir => "$out", repo_files() } );
    render_all( load_config($config_file) );
    my $row = read_json( $out->child("index.json") )->[0];
    is $row->{counts}{code}, 1,                      "in the counts";
    is $row->{merge_score},  178,                    "in the score";
    is $row->{verdict},      "Fix the build first.", "in the verdict";
    my $page = $out->child(qw( pr 3.html ))->slurp_utf8;
    is [ $page =~ /<\/span>(One|Two)\./g ], ["One"], "and on the page";
};

subtest "open pull requests with a merge conflict get a show stopper" => sub {
    my $dir = tempdir;
    my $out = tempdir;
    write_json(
        $dir->child("prs.json"),
        {
            4 => { number => 4, state => "open",   mergeable => "CONFLICTING" },
            5 => { number => 5, state => "merged", mergeable => "CONFLICTING" },
            6 => { number => 6, state => "open",   mergeable => "MERGEABLE" },
        }
    );
    add_review( $dir, $_, "sha$_", "2026-12-01T00:00:00Z",
        { summary => "S", verdict => "", findings => [] } )
      for 4 .. 6;
    my $config_file = $dir->child("config.json");
    write_json( $config_file, { state_dir => "$dir", out_dir => "$out", repo_files() } );
    render_all( load_config($config_file) );
    my %stoppers = map +( $_->{number} => $_->{show_stoppers} ),
      read_json( $out->child("index.json") )->@*;
    is \%stoppers, { 4 => 1, 5 => 0, 6 => 0 }, "only while the pull request is open";
    like $out->child(qw( pr 4.html ))->slurp_utf8,
      qr/merge conflict with blead\. This finding comes from GitHub,/,
      "the finding says where it comes from";
};

subtest "the state badge shows GitHub's review decision for open pull requests" => sub {
    my $dir      = tempdir;
    my $out      = tempdir;
    my %approval = ( review_decision => "APPROVED", approved_by => [qw( tonycoz Leont )] );
    write_json(
        $dir->child("prs.json"),
        {
            4 => { number => 4, state => "open", %approval },
            5 => {
                number               => 5,
                state                => "open",
                review_decision      => "CHANGES_REQUESTED",
                approved_by          => ["tonycoz"],
                changes_requested_by => ["khwilliamson"],
            },
            6 => { number => 6, state => "open",   review_decision => "REVIEW_REQUIRED" },
            7 => { number => 7, state => "open",   draft => 1, %approval },
            8 => { number => 8, state => "merged", %approval },
        }
    );
    add_review( $dir, $_, "sha$_", "2026-12-01T00:00:00Z",
        { summary => "S", verdict => "", findings => [] } )
      for 4 .. 8;
    my $config_file = $dir->child("config.json");
    write_json( $config_file, { state_dir => "$dir", out_dir => "$out", repo_files() } );
    render_all( load_config($config_file) );
    my %badges = $out->child("index.html")->slurp_utf8 =~
      m{<tr [^>]*data-state="open".*?#(\d)&nbsp;.*?(<span class="state .*?</span>)}g;
    is $badges{4},
      q(<span class="state approved" title="approved by @tonycoz, @Leont">approved</span>),
      "approved, with the approvers on hover";
    is $badges{5},
        q(<span class="state changes")
      . q( title="changes requested by @khwilliamson; approved by @tonycoz">)
      . q(changes requested</span>), "changes requested, with every reviewer's latest opinion";
    is $badges{6}, q(<span class="state open">open</span>),   "open while there is no decision";
    is $badges{7}, q(<span class="state draft">draft</span>), "drafts stay drafts";
    like $out->child(qw( pr 8.html ))->slurp_utf8, qr{<span class="state merged">merged</span>},
      "and closed or merged ones show only that";
    is read_json( $out->child("index.json") )->[-1]{review_decision}, "APPROVED",
      "index.json has the decision";
};

subtest "reports say when the pull request has a newer push than the reviewed one" => sub {
    my $dir       = tempdir;
    my $out       = tempdir;
    my %open_pull = ( state => "open", head_seen_at => "2026-12-02T10:00:00Z" );
    write_json(
        $dir->child("prs.json"),
        {
            4 => { number => 4, url => "https://u/4", head_sha => "new4",     %open_pull },
            5 => { number => 5, url => "https://u/5", head_sha => "rebased5", %open_pull },
            6 => { number => 6, url => "https://u/6", head_sha => "sha6",     %open_pull },
            7 => { number => 7, url => "https://u/7", head_sha => "new7",     state => "merged" },
        }
    );
    add_review( $dir, $_, "sha$_", "2026-12-01T00:00:00Z",
        { summary => "S", verdict => "", findings => [] } )
      for 4 .. 7;
    write_json( $dir->child(qw( queue 5 rebased5 pr.json )), { same_diff_as => "sha5" } );
    my $config_file = $dir->child("config.json");
    write_json( $config_file, { state_dir => "$dir", out_dir => "$out", repo_files() } );
    render_all( load_config($config_file) );
    my %rows = map +( $_->{number} => $_ ), read_json( $out->child("index.json") )->@*;
    is $rows{6}{newer_head}, undef, "index.json has no newer push when the newest is reviewed";
    is $rows{7}{newer_head}, undef, "or the pull request is no longer open";
    is $rows{4}{newer_head},
      { sha => "new4", seen_at => "2026-12-02T10:00:00Z", same_changes => 0 },
      "but names one that isn't reviewed";
    is $rows{5}{newer_head}{same_changes}, 1, "and says when it has the reviewed changes";
    my $time = qr{<time[^>]*>2026-12-02 10:00 UTC</time>};
    like $out->child(qw( pr 4.html ))->slurp_utf8,
      qr{A newer push, <a href="https://u/4/commits/new4">new4</a> at $time, isn't reviewed yet},
      "the report page says that the review may be outdated";
    like $out->child(qw( pr 5.html ))->slurp_utf8,
      qr{The newer push <a href="https://u/5/commits/rebased5">rebased5</a> has the same changes},
      "or that the newer push needs no review";
    like $out->child(qw( pr 6.html ))->slurp_utf8,
      qr{commit <a href="https://u/6/commits/sha6">sha6</a> reviewed <time},
      "report pages name the reviewed commit";
    my $index_html = $out->child("index.html")->slurp_utf8;
    like $index_html, qr{<a href="pr/4.html">[^<]*</a> <span class="state newer"},
      "the table marks the outdated review";
    like $index_html, qr{<b>1</b>with a newer push not reviewed yet</span>}, "and counts it";
};

subtest "table rows without findings" => sub {
    my $dir = tempdir;
    my $out = tempdir;
    write_json( $dir->child("prs.json"), { 5 => { number => 5, title => "T5", state => "open" } } );
    add_review( $dir, 5, "sha5", "2026-12-01T00:00:00Z",
        { summary => "S", verdict => "", findings => [] } );
    my $config_file = $dir->child("config.json");
    write_json( $config_file, { state_dir => "$dir", out_dir => "$out", repo_files() } );
    render_all( load_config($config_file) );
    like $out->child("index.html")->slurp_utf8, qr/<tr [^>]*data-cats="none" /,
      "a row without findings has the category none, for the button no findings";
};

subtest "platform tags" => sub {
    my $dir = tempdir;
    my $out = tempdir;
    write_json( $dir->child("prs.json"),
        { map +( $_ => { number => $_, title => "T$_", state => "open" } ), 6 .. 9 } );
    add_review( $dir, $_, "sha$_", "2026-12-01T00:00:00Z",
        { summary => "S", verdict => "", findings => [] } )
      for 6 .. 9;
    add_platforms( $dir, 6, [qw( windows msvc )], [], "Only MSVC builds on Windows." );
    add_platforms( $dir, 7, ["all"], ["windows"],     "Everywhere. A new test uses `fork`." );
    add_platforms( $dir, 8, ["vms"], [],              "Only the VMS build." );
    my $config_file = $dir->child("config.json");
    write_json( $config_file, { state_dir => "$dir", out_dir => "$out", repo_files() } );
    render_all( load_config($config_file) );
    my %rows       = map +( $_->{number} => $_ ), read_json( $out->child("index.json") )->@*;
    my $index_html = $out->child("index.html")->slurp_utf8;

    is [ $rows{6}->@{qw( platforms at_risk platform_reason )} ],
      [ [qw( windows msvc )], [], "Only MSVC builds on Windows." ], "index.json has the tags";
    is $rows{9}{platforms}, undef, "or nothing while there are none";
    like $index_html,
qr{<td class="plat-cell" data-sort="Windows MSVC" title="Only MSVC builds on Windows\."><span class="plat">Windows</span> <span class="plat">MSVC</span></td>},
      "the table shows the tags as chips, with the reason on hover";
    like $index_html,
qr{<td class="plat-cell" data-sort="zzz" [^>]*><span class="plat all">all</span> <span class="plat risk">Windows\?</span></td>},
      "platforms a change might break get a question mark, and changes for all sort last";
    like $index_html,
qr{title="Only the VMS build\. perl5&#39;s CI doesn&#39;t build on&#10;VMS\."><span class="plat no-ci">VMS},
      "platforms without CI get a dashed outline and say so on hover";
    like $index_html, qr{<td class="plat-cell zero" data-sort="zzzz">&middot;</td>},
      "untagged pull requests sort below all";
    like $index_html, qr{<tr [^>]*data-platforms="all windows">},
      "rows carry their tags, at-risk platforms included";
    like $index_html, qr{<tr [^>]*data-platforms="">}, "or none";
    like $index_html, qr{<details class="pr" id="pr7" [^>]*data-platforms="all windows">},
      "and so do cards";
    like $index_html,
qr{<p class="platform-line"><strong>Platforms</strong> <span class="plat all">all</span> <span class="plat risk">Windows\?</span> Everywhere\. A new test uses <code>fork</code>\.</p>},
      "cards show the tags and the reason";
    like $index_html,
qr{Platforms:</strong>\n<button type="button" data-plat-all aria-pressed="true"[^>]*>all tags</button>\n<button type="button" data-plat-group="vms" aria-pressed="true"[^>]*>no CI</button>\n},
      "the platform filter starts with toggles for all tags and those without CI";
    like $index_html,
qr{data-plat="all" aria-pressed="false">cross-platform <span class="n-of">1</span></button>\n<button [^>]*data-plat="windows" aria-pressed="false">Windows <span class="n-of">2</span>},
      "then a button per tag in use, with how many pull requests have it";
    like $index_html, qr{<button type="button" class="hide-plat no-ci" data-plat="vms"},
      "buttons for platforms without CI are marked";
    like $index_html, qr{<b>2</b>platform-specific</span>},
      "the key figures count the open pull requests for specific platforms";
};

sub add_platforms ( $dir, $number, $platforms, $at_risk, $reason ) {
    write_json( $dir->child( reviews => $number, "sha$number", "platforms.json" ),
        { status => "tagged", platforms => $platforms, at_risk => $at_risk, reason => $reason } );
    return;
}

subtest "feeds announce finished reviews, for all pull requests and per author" => sub {
    my $dir = tempdir;
    my $out = tempdir;
    write_json(
        $dir->child("prs.json"),
        {
            10 => {
                number    => 10,
                title     => "Fix <thing>",
                author    => "alice",
                url       => "https://u/10",
                state     => "open",
                mergeable => "CONFLICTING",
            },
            11 => {
                number => 11,
                title  => "T11",
                author => "carol",
                url    => "https://u/11",
                state  => "open"
            },
            12 => {
                number => 12,
                title  => "T12",
                author => "bob",
                url    => "https://u/12",
                state  => "merged"
            },
        }
    );
    add_review(
        $dir, 10, "old10",
        "2026-12-01T00:00:00Z",
        {
            summary  => "S",
            verdict  => "Add a test.",
            findings => [ finding( test => low => "T." ) ]
        }
    );
    add_review( $dir, 10, "new10", "2026-12-05T00:00:00Z", $review );
    review_twice( $dir, 10, "new10" );
    write_json( $dir->child(qw( reviews 10 new10 second.json )), { status => "reviewed" } );
    write_json( $dir->child(qw( reviews 10 new10 merge.json )),
        { $review->%*, status => "merged", merged_at => "2026-12-05T02:00:00Z" } );
    write_json( $dir->child(qw( reviews 10 new10 consolidate.json )),
        { $review->%*, status => "consolidated", consolidated_at => "2026-12-05T03:00:00Z" } );
    add_review( $dir, 11, "sha11", "2026-12-06T00:00:00Z", $review );
    review_twice( $dir, 11, "sha11" );
    add_review( $dir, 12, "sha12", "2026-12-03T00:00:00Z",
        { summary => "S", verdict => "", findings => [] } );
    my $config_file = $dir->child("config.json");
    write_json( $config_file,
        { state_dir => "$dir", out_dir => "$out", base_url => "https://example.org", repo_files() }
    );
    render_all( load_config($config_file) );

    my $all     = $out->child("reviews.atom")->slurp_raw;
    my @entries = $all =~ m{<entry>(.*?)</entry>}gs;
    is [ map /<id>([^<]+)/, @entries ],
      [ map "tag:example.org,2026-12-22:pr/$_", qw( 10/new10 12/sha12 10/old10 ) ],
      "the feed of all reviews lists every finished review, newest first";
    like $all, qr{<link href="https://example.org/reviews.atom" rel="self"/>}, "and links itself";
    like $all, qr{<updated>2026-12-05T03:00:00Z</updated>}, "it was updated with its newest entry";
    like $entries[0],
      qr{<title>#10 Fix &lt;thing&gt; \(1 show stopper, 2 code, 1 for the contributor\)</title>},
      "an entry's title has the counts, show stoppers first, without GitHub's merge conflict";
    like $entries[0], qr{<link [^>]*href="https://example.org/pr/10.html"},
      "it links the report page";
    like $entries[0], qr{<published>2026-12-05T00:00:00Z</published>},
      "it was published when the review was written";
    like $entries[0], qr{<updated>2026-12-05T03:00:00Z</updated>},
      "and updated when its last step changed the findings";
    like $entries[0],
qr{<content type="html">&lt;p&gt;&lt;strong&gt;1 show stopper&lt;/strong&gt;, 2 code, 1 for the contributor&lt;/p&gt;\n&lt;p&gt;Needs work\.&lt;/p&gt;},
      "its content has the counts and the verdict";
    like $entries[0],
qr{commit &lt;a href=&#34;https://u/10/commits/new10&#34;&gt;new10&lt;/a&gt; &#38;middot; review after a push},
      "and says that it reviews a push";
    like $entries[2], qr{&#38;middot; first review&lt;/p&gt;}, "or the first push";
    like $entries[1], qr{<title>#12 T12 \(no findings\)</title>},
      "a review without findings says so";
    like $entries[1],
      qr{<content type="html">&lt;p&gt;No issues found\.&lt;/p&gt;\n&lt;p&gt;&lt;a },
      "and has no verdict paragraph when the verdict is empty";

    my $alice = $out->child(qw( authors alice.atom ))->slurp_raw;
    is [ $alice =~ m{<id>tag:example.org,2026-12-22:pr/([^<]+)</id>}g ], [qw( 10/new10 10/old10 )],
      "an author's feed has only their pull requests";
    like $alice,
      qr{<title>#10 Fix &lt;thing&gt; \(1 show stopper,.*<content type="html">&lt;p&gt;}s,
      "with the same title and content as in the feed of all reviews";
    like $alice, qr{<title>LLM Reviews of Perl5 Pull Requests by \@alice</title>},
      "and says whose they are";
    my $carol = $out->child(qw( authors carol.atom ))->slurp_raw;
    is [ $carol =~ m{<entry>}g ], [], "a review waiting for its second review is left out";
    like $carol, qr{<feed }, "but the author still gets a feed, because the pages link it";

    my $index_html = $out->child("index.html")->slurp_utf8;
    like $index_html,
qr{<link rel="alternate" type="application/atom\+xml" title="LLM reviews of all Perl5 pull requests" href="reviews.atom">},
      "the index announces the feed of all reviews";
    like $index_html, qr{New reviews come as an <a href="reviews.atom">Atom feed</a>},
      "and links it under the title";
    like $index_html, qr{id="hide-authors" .*?</select>\n<span id="author-feeds"></span>}s,
      "the author filter has room for the feeds of the authors picked";
    like $index_html,
qr{\@alice</a> <span class="name">Name 10</span> \(<a class="feed" href="authors/alice.atom" title="LLM reviews of Perl5 pull requests by \@alice, as an Atom feed">feed</a>\)},
      "cards link their author's feed";
    my $page = $out->child(qw( pr 10.html ))->slurp_utf8;
    like $page,
qr{<link rel="alternate" [^>]*href="\.\./reviews.atom">\n<link rel="alternate" [^>]*title="LLM reviews of Perl5 pull requests by \@alice" href="\.\./authors/alice.atom">},
      "report pages announce the feed of all reviews and the author's";
    like $page, qr{\(<a class="feed" href="\.\./authors/alice.atom"}, "and link the author's";
};

sub review_twice ( $dir, $number, $sha ) {
    my $meta = $dir->child( reviews => $number, $sha, "meta.json" );
    write_json( $meta, { read_json($meta)->%*, review_twice => 1 } );
    return;
}

subtest "expiry warnings show on every page and in status.json" => sub {
    my $dir = tempdir;
    my $out = tempdir;
    add_review( $dir, 3, "ddd", "2026-12-01T00:00:00Z", $review );
    my $soon        = POSIX::strftime( "%Y-%m-%d", gmtime( time + 5 * 86400 ) );
    my $config_file = $dir->child("config.json");
    write_json( $config_file,
        { state_dir => "$dir", out_dir => "$out", claude_token_expires => $soon, repo_files() } );
    render_all( load_config($config_file) );
    like $out->child("index.html")->slurp_utf8,
      qr/<div class="expiry">\n<p>The Claude Code token expires in 5 days/;
    like $out->child(qw( pr 3.html ))->slurp_utf8, qr/<div class="expiry">/;
    like read_json( $out->child("status.json") )->{expiries},
      [ { name => "Claude Code token", expires_on => $soon, warn => 1 } ];
};

subtest "pages have no expiry box when nothing expires soon" => sub {
    my $dir = tempdir;
    my $out = tempdir;
    add_review( $dir, 3, "ddd", "2026-12-01T00:00:00Z", $review );
    my $config_file = $dir->child("config.json");
    write_json(
        $config_file,
        {
            state_dir            => "$dir",
            out_dir              => "$out",
            claude_token_expires => "2099-01-01",
            repo_files()
        }
    );
    render_all( load_config($config_file) );
    my $index_html = $out->child("index.html")->slurp_utf8;
    unlike $index_html, qr/class="expiry"/;
    unlike $index_html, qr/id="open-only"/, "no open-only filter while no pull request is closed";
    like $index_html,   qr/<select id="show-authors"/, "but still the author filters";
};

done_testing;

sub repo_files () {
    return (
        prompt             => "$FindBin::Bin/../prompt.md",
        claude_settings    => "$FindBin::Bin/../deploy/claude-settings.json",
        merge_prompt       => "$FindBin::Bin/../merge-prompt.md",
        consolidate_prompt => "$FindBin::Bin/../consolidate-prompt.md",
        impact_prompt      => "$FindBin::Bin/../impact-prompt.md",
        platform_prompt    => "$FindBin::Bin/../platform-prompt.md",
    );
}
