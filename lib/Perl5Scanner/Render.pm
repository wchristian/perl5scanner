package Perl5Scanner::Render;
use strictures 2;
use experimental qw( signatures postderef );

use Exporter 'import';
use CommonMark;
use Digest::SHA 'sha256_base64';
use Encode 'encode_utf8';
use HTML::Entities 'encode_entities';
use List::Util qw( max min sum0 );
use Path::Tiny 'path';
use Text::Wrap ();
use URI::Escape 'uri_escape';
use XML::Atom::SimpleFeed;
use Perl5Scanner::Expiry qw( expiry_items expiry_warnings );
use Perl5Scanner::Files qw( read_json write_json now_iso );
use Perl5Scanner::Review '%categories';
use Perl5Scanner::Review::Consolidate 'pending_consolidations';
use Perl5Scanner::Review::Merge qw( shown_review pending_merges );
use Perl5Scanner::Review::Platforms '@platform_tags';
use Perl5Scanner::Review::Second 'pending_second_reviews';

our @EXPORT_OK = qw( markdown_html count_findings collect_reports render_all );

=head1 NAME

Perl5Scanner::Render - turn reviews into the public report pages and the index

=head1 SYNOPSIS

    my @reports = render_all($config);

Writes C<pr/E<lt>numberE<gt>.html> for every reviewed pull request, plus
C<index.html>, with a summary table and every report, C<index.json>,
C<status.json>, with the expiry dates from L<Perl5Scanner::Expiry>, and Atom
feeds of finished reviews, C<reviews.atom> for all pull requests and
C<authors/E<lt>loginE<gt>.atom> for each author's, into the output directory.
Every page shows that module's warnings at the top. Review text is LLM output,
so it is rendered by CommonMark, which drops raw HTML and unsafe links, and
every page carries a Content-Security-Policy that allows no script but the
page's own one, by its hash. That script filters and sorts, and
on the index fills the pipeline panel from C<pipeline.json>, which
L<Perl5Scanner::Pipeline> writes; the policy lets it load files from the same
site only.

=cut

my @category_order = qw( stopper code test doc comment contributor );

# The bands of impact-prompt.md, in its words but shorter
my @impact_scale = (
    [ "0"          => "nobody would notice" ],
    [ "1&ndash;2"  => "only people who build or develop perl, or a very rare case" ],
    [ "3&ndash;4"  => "some users, in a narrow area" ],
    [ "5&ndash;6"  => "many users of one feature or platform" ],
    [ "7&ndash;8"  => "a large part of Perl users" ],
    [ "9&ndash;10" => "almost every Perl user" ],
);

my %platform_labels = (
    all     => "all",
    unix    => "Unix-like",
    linux   => "Linux",
    macos   => "macOS",
    bsd     => "BSD",
    solaris => "Solaris",
    aix     => "AIX",
    hpux    => "HP-UX",
    haiku   => "Haiku",
    android => "Android",
    windows => "Windows",
    cygwin  => "Cygwin",
    vms     => "VMS",
    zos     => "z/OS",
    msvc    => "MSVC",
    mingw   => "MinGW",
    gcc     => "gcc",
    clang   => "clang",
    other   => "other",
);

# Marks the platforms that perl5's GitHub CI (.github/workflows/testsuite.yml
# in perl5) doesn't build on, because changes for them need a tester with such
# a machine. "other" is left out, because the reason names the platform.
my %without_ci = map +( $_ => 1 ), qw( bsd solaris aix hpux haiku android vms zos );

sub markdown_html ($markdown) { CommonMark->markdown_to_html($markdown) }

sub inline_html ($markdown) {
    my $html = markdown_html( $markdown // "" );
    $html =~ s{\A<p>(.*)</p>\n\z}{$1}s if ( () = $html =~ /<p>/g ) == 1;
    return $html;
}

sub h ($text) { encode_entities( $text // "", q(<>&"') ) }

=head2 count_findings

    my $counts = count_findings($review);    # { stopper => 1, code => 2, ... }

Counts the review's findings per category.

=cut

sub count_findings ($review) {
    my %counts = map +( $_ => 0 ), @category_order;
    $counts{ $_->{category} }++ for $review->{findings}->@*;
    return \%counts;
}

=head2 collect_reports

Returns one hashref per reviewed pull request, newest pull request first: its
C<prs.json> data, size and author name from its queue entry, and C<revisions>,
newest first, each with sha, status, timestamps, model, effort, perl5scanner commit,
cost, blead commit,
review (see L<Perl5Scanner::Review::Merge/shown_review>) and counts. The newest revision of an
open pull request that GitHub reports as conflicting gets a show stopper
finding that says so. When an open pull request's head on GitHub isn't its
newest reviewed revision, C<newer_head> names it, says when fetch first saw it,
and whether it has the same changes as the reviewed one.

=cut

sub collect_reports ($config) {
    my $state_dir = path( $config->{state_dir} );
    my $reviews   = $state_dir->child("reviews");
    return if not $reviews->exists;
    my $prs = read_json( $state_dir->child("prs.json"), {} );
    my @reports;
    for my $pr_dir ( grep -d, $reviews->children ) {
        my @revisions = sort { $b->{reviewed_at} cmp $a->{reviewed_at} }
          map revision($_), grep $_->child("review.json")->exists, $pr_dir->children;
        next if not @revisions;
        my $number = $pr_dir->basename;
        my $pull =
          read_json( $state_dir->child( queue => $number, $revisions[0]{sha}, "pr.json" ), {} );
        push @reports, {
            $pull->%{
                qw( title author author_name url created_at additions deletions changed_files
                  omitted_files )
            },
            state => "unknown",
            ( $prs->{$number} // {} )->%*,
            number    => 0 + $number,
            revisions => \@revisions,
        };
        add_conflict_finding( $revisions[0] )
          if $reports[-1]{state} eq "open" and ( $reports[-1]{mergeable} // "" ) eq "CONFLICTING";
        $reports[-1]{newer_head} = newer_head( $state_dir, $reports[-1] );
    }
    return sort { $b->{number} <=> $a->{number} } @reports;
}

sub add_conflict_finding ($revision) {
    unshift $revision->{review}{findings}->@*,
      {
        category    => "stopper",
        severity    => "high",
        checked     => 1,
        from_github => 1,
        text        => "GitHub reports a merge conflict with blead. This finding comes from GitHub,"
          . " not from the review, and goes away once GitHub no longer reports the conflict.",
      };
    $revision->{counts} = count_findings( $revision->{review} );
    return;
}

sub newer_head ( $state_dir, $report ) {
    my ( $number, $sha ) = $report->@{qw( number head_sha )};
    return undef if $report->{state} ne "open" or not $sha;
    return undef if $sha eq $report->{revisions}[0]{sha};
    my $pull = read_json( $state_dir->child( queue => $number, $sha, "pr.json" ), {} );
    return {
        sha          => $sha,
        seen_at      => $report->{head_seen_at},
        same_changes => $pull->{same_diff_as} ? 1 : 0,
    };
}

sub revision ($dir) {
    my $meta   = read_json( $dir->child("meta.json"), {} );
    my $review = shown_review($dir);
    return {
        dir         => "$dir",
        finished_at => finished_at( $dir, $meta ),
        sha         => $dir->basename,
        status      => $meta->{status}      // "reviewed",
        reviewed_at => $meta->{reviewed_at} // "",
        model       => $meta->{model}       // "",
        model_id    => $meta->{model_id},
        effort      => $meta->{effort},
        code_commit => $meta->{code_commit},
        claude_code => $meta->{claude_code_version},
        model_name  => model_name($meta),
        cost_usd    => $meta->{cost_usd},
        blead_sha   => $meta->{blead_sha},
        review      => $review,
        impact      => { read_json( $dir->child("impact.json"), {} )->%{qw( impact reason )} },
        platforms   =>
          { read_json( $dir->child("platforms.json"), {} )->%{qw( platforms at_risk reason )} },
        counts => count_findings($review),
    };
}

# The time of the last step that changed the shown findings.
sub finished_at ( $dir, $meta ) {
    my @times = grep defined, $meta->{reviewed_at},
      read_json( $dir->child("merge.json"),       {} )->{merged_at},
      read_json( $dir->child("consolidate.json"), {} )->{consolidated_at};
    return ( sort @times )[-1];
}

sub render_all ($config) {
    my $out     = path( $config->{out_dir} );
    my @reports = collect_reports($config);
    my $cost    = api_cost( $config, scalar @reports );
    $out->child("pr")->mkpath;
    $out->child( pr => "$_->{number}.html" )->spew_utf8( report_page( $config, $cost, $_ ) )
      for @reports;
    $out->child("index.html")->spew_utf8( index_page( $config, $cost, @reports ) );
    $out->child("prompt.html")->spew_utf8( prompt_page($config) );
    write_json( $out->child("index.json"), [ map index_row($_), @reports ] );
    write_json( $out->child("status.json"),
        { updated_at => now_iso(), expiries => [ expiry_items($config) ] } );
    write_feeds( $config, $out, @reports );
    return @reports;
}

my @run_records =
  qw( meta.json second.json merge.json consolidate.json filter.json impact.json platforms.json );

# Adds up the API-price cost that Claude Code reports for each run. A record
# keeps only its last attempt's cost, so retried runs count once.
sub api_cost ( $config, $pull_requests ) {
    my $reviews = path( $config->{state_dir} )->child("reviews");
    my @costs   = grep defined, map read_json($_)->{cost_usd}, grep $_->exists,
      map revision_records($_), grep -d, $reviews->exists ? $reviews->children : ();
    return { runs => scalar @costs, usd => sum0(@costs), pull_requests => $pull_requests };
}

sub revision_records ($pr_dir) { map run_records($_), grep -d, $pr_dir->children }
sub run_records ($sha_dir) { map $sha_dir->child($_), @run_records }

sub model_name ($meta) {
    my $id = $meta->{model_id} // "";
    return $id =~ /\Aclaude-([a-z]+)-(\d+)-(\d+)\z/
      ? "Claude \u$1 $2.$3"
      : $id || $meta->{model} || "an unknown model";
}

sub index_row ($report) {
    my $latest = $report->{revisions}[0];
    return {
        $report->%{
            qw( number title author author_name url state created_at additions deletions changed_files
              review_decision )
        },
        reviewed_at     => $latest->{reviewed_at},
        head_sha        => $latest->{sha},
        newer_head      => $report->{newer_head},
        blead_sha       => $latest->{blead_sha},
        model_id        => $latest->{model_id},
        effort          => $latest->{effort},
        code_commit     => $latest->{code_commit},
        claude_code     => $latest->{claude_code},
        status          => $latest->{status},
        counts          => $latest->{counts},
        show_stoppers   => $latest->{counts}{stopper},
        merge_score     => merge_score($report),
        impact          => $latest->{impact}{impact},
        impact_reason   => $latest->{impact}{reason},
        platforms       => $latest->{platforms}{platforms},
        at_risk         => $latest->{platforms}{at_risk},
        platform_reason => $latest->{platforms}{reason},
        summary         => $latest->{review}{summary},
        verdict         => $latest->{review}{verdict},
        report          => "pr/$report->{number}.html",
    };
}

my %finding_weight =
  ( stopper => 50, code => 10, test => 5, doc => 3, comment => 2, contributor => 1 );
my %severity_factor = ( high => 3, med => 2, low => 1 );

sub merge_score ($report) {
    my $latest = $report->{revisions}[0];
    return undef if $latest->{status} ne "reviewed";
    my $findings = sum0 map $finding_weight{ $_->{category} } * $severity_factor{ $_->{severity} },
      $latest->{review}{findings}->@*;
    my $lines = ( $report->{additions} // 0 ) + ( $report->{deletions} // 0 );
    return int( $findings + 2 * log( 1 + $lines ) / log(2) + 0.5 );
}

my $style = <<~'END';
    :root {
      --bg: #fbfaf8; --fg: #1d1d1f; --muted: #6b6b70; --card: #ffffff; --line: #e4e2dd;
      --stopper: #b3261e; --code: #9a5b00; --test: #1f6fb2; --doc: #5b3fa0; --comment: #2e7d4f; --contributor: #6b6b70;
      --high: #b3261e; --med: #b26a00; --low: #6b6b70; --banner: #fff6d8; --banner-line: #e6cf7a;
      --tint-good: oklch(0.95 0.035 150); --tint-bad: oklch(0.94 0.035 25);
    }
    @media (prefers-color-scheme: dark) {
      :root { --bg: #161618; --fg: #ececee; --muted: #9a9aa2; --card: #1f1f22; --line: #333338;
        --stopper: #ff6b61; --code: #f0a640; --test: #6fb2f0; --doc: #b49cf0; --comment: #6fd19a; --contributor: #9a9aa2;
        --high: #ff6b61; --med: #f0a640; --low: #9a9aa2; --banner: #2c2716; --banner-line: #5c4f22;
        --tint-good: oklch(0.30 0.035 150); --tint-bad: oklch(0.30 0.035 25); }
    }
    * { box-sizing: border-box; }
    body { margin: 0; font: 16px/1.55 system-ui, -apple-system, "Segoe UI", sans-serif; background: var(--bg); color: var(--fg); }
    main { max-width: 1240px; margin: 0 auto; padding: 32px 20px 80px; }
    h1 { font-size: 26px; margin: 0 0 6px; }
    .sub { color: var(--muted); margin: 0 0 20px; }
    a { color: inherit; }
    [title]:not(button) { text-decoration: underline dashed color-mix(in srgb, currentColor 40%, transparent) 1px; text-underline-offset: 3px; }
    code { font: 13px/1.4 ui-monospace, "Cascadia Mono", Consolas, monospace; background: color-mix(in srgb, var(--line) 50%, transparent); padding: 1px 4px; border-radius: 4px; }
    pre { background: color-mix(in srgb, var(--line) 50%, transparent); padding: 8px; overflow-x: auto; border-radius: 6px; }
    pre code { background: none; padding: 0; }
    .intro { background: var(--card); border: 1px solid var(--line); border-radius: 10px; padding: 14px 20px; margin-bottom: 20px; }
    .intro p { margin: 6px 0; }
    main p, .what, .verdict, ul.findings > li, .prompt-text { max-width: 75ch; }
    main p, ul.findings > li, .prompt-text li { text-align: justify; hyphens: auto; }
    .intro.banner { columns: 3 19em; column-gap: 32px; }
    .banner { background: var(--banner); border-color: var(--banner-line); }
    .source { display: flex; flex-wrap: wrap; gap: 8px 16px; align-items: center; background: var(--card); border: 1px solid var(--line); border-left: 4px solid var(--test); border-radius: 10px; padding: 12px 20px; margin-bottom: 20px; }
    .pipeline { background: var(--card); border: 1px solid var(--line); border-radius: 10px; padding: 10px 20px; margin-bottom: 20px; font-size: 14px; }
    .pipeline h2 { font-size: 13px; text-transform: uppercase; letter-spacing: .04em; color: var(--muted); margin: 0 0 4px; }
    .pipeline-columns { display: grid; grid-template-columns: repeat(auto-fit, minmax(min(22em, 100%), 1fr)); gap: 10px 32px; }
    .pipeline ul { list-style: none; padding: 0; margin: 0; }
    .pipeline ul.running:not(:empty) { border-top: 1px solid var(--line); margin-top: 8px; padding-top: 6px; }
    .pipeline li { margin: 2px 0; font-variant-numeric: tabular-nums; display: flex; gap: .45em; white-space: nowrap; }
    .pipeline li strong { min-width: 7.5em; }
    .pipeline li .detail { color: var(--muted); overflow: hidden; text-overflow: ellipsis; min-width: 0; }
    .pipeline li .detail::before { content: "\2014"; margin: 0 .5em 0 .15em; opacity: .6; }
    .pipeline li .title { overflow: hidden; text-overflow: ellipsis; min-width: 0; }
    .pipeline li .title + .detail { flex-shrink: 0; }
    .pipeline li.warn { color: var(--stopper); }
    .pipeline li.none { color: var(--muted); }
    .prompt-layout { display: grid; grid-template-columns: minmax(0, 75ch) minmax(16em, 1fr); gap: 0 32px; align-items: start; }
    .prompt-text { background: var(--card); border: 1px solid var(--line); border-radius: 10px; padding: 6px 24px; }
    .prompt-side h2, .prompt-layout > h2 { font-size: 16px; margin: 18px 0 8px; }
    .prompt-side pre, .prompt-text pre { white-space: pre-wrap; font-size: 12px; }
    .source-text { flex: 1 1 420px; }
    .source-links { flex: 0 1 auto; }
    .source .mark { flex: none; width: 44px; height: 44px; fill: var(--fg); }
    .source p { margin: 6px 0; }
    .button { display: inline-block; margin: 2px 8px 2px 0; padding: 5px 14px; border: 1px solid var(--test); border-radius: 6px; color: var(--test); font-weight: 600; text-decoration: none; }
    .button:hover { background: var(--test); color: var(--card); }
    .expiry { background: var(--card); border: 2px solid var(--stopper); border-radius: 10px; padding: 10px 20px; margin-bottom: 20px; }
    .expiry p { margin: 4px 0; }
    .controls { display: flex; flex-wrap: wrap; gap: 8px; align-items: center; margin: 0 0 16px; }
    .controls label { display: inline-flex; align-items: center; gap: 6px; padding: 4px 10px; border: 1px solid var(--line); border-radius: 999px; background: var(--card); cursor: pointer; user-select: none; font-size: 13px; }
    .controls input { margin: 0; }
    #to-bottom { margin-left: auto; }
    #author-feeds { display: flex; flex-wrap: wrap; gap: 4px 10px; font-size: 13px; }
    #author-feeds:empty { display: none; }
    .controls button, .controls select { font: inherit; font-size: 13px; padding: 4px 10px; border: 1px solid var(--line); border-radius: 999px; background: var(--card); color: inherit; cursor: pointer; }
    .controls button:hover, .controls select:hover { border-color: currentColor; }
    .controls button[aria-pressed="true"] { background: var(--fg); border-color: var(--fg); color: var(--bg); }
    .controls button[aria-pressed="mixed"] { background: var(--muted); border-color: var(--muted); color: var(--bg); }
    .controls button.hide-cat { border-color: var(--cat); background: var(--cat); color: var(--card); }
    .controls button.hide-cat[aria-pressed="true"] { background: var(--card); color: var(--cat); }
    .controls button.hide-cat.none { --cat: var(--fg); }
    table.summary { width: 100%; border-collapse: collapse; background: var(--card); border: 1px solid var(--line); margin-bottom: 28px; font-size: 15px; font-variant-numeric: tabular-nums; }
    table.summary th, table.summary td { padding: 7px 10px; border-bottom: 1px solid var(--line); text-align: left; vertical-align: top; }
    table.summary th { font-size: 13px; font-weight: 600; color: var(--muted); cursor: pointer; user-select: none; }
    table.summary thead th { position: sticky; top: 0; z-index: 1; background: var(--card); box-shadow: 0 1px 0 var(--line); }
    table.summary td.n { text-align: center; font-variant-numeric: tabular-nums; }
    table.summary td.github, table.summary td.opened, .who .user, .who .name { white-space: nowrap; }
    table.summary td.report { min-width: 15em; } table.summary td.report a { overflow-wrap: anywhere; }
    table.summary td.opened { color: var(--muted); font-size: 13px; }
    table.summary a { text-decoration: none; }
    table.summary a:hover { text-decoration: underline; }
    table.summary tbody tr:hover { background: color-mix(in srgb, var(--line) 35%, transparent); }
    table.summary td .state { margin-left: 0; }
    .table-wrap { margin-bottom: 28px; }
    .stats { display: flex; flex-wrap: wrap; gap: 6px 22px; margin: 6px 0 20px; max-width: none; color: var(--muted); font-size: 14px; }
    .stats b { display: block; color: var(--fg); font-size: 28px; font-weight: 600; line-height: 1.2; font-variant-numeric: tabular-nums; }
    .table-wrap table.summary { margin-bottom: 0; }
    table.summary tr.beyond { display: none; }
    .more { font: inherit; font-size: 14px; background: var(--card); cursor: pointer; margin: 10px 0 0; }
    .more[hidden] { display: none; }
    table.summary th.score { text-align: center; }
    table.summary td.big-impact { font-weight: 700; }
    table.summary td.faded { color: color-mix(in oklab, var(--fg) var(--ink), var(--muted)); }
    table.summary td.close { font-weight: 700; }
    table.summary td.tinted { background: color-mix(in oklab, var(--tint-bad) var(--badness), var(--tint-good)); }
    table.summary td.faded { background: color-mix(in oklab, var(--tint-good) var(--strength), var(--card)); }
    table.summary td .of { color: var(--muted); font-weight: 400; font-size: 11px; }
    .impact, .platform-line { margin: 0 0 14px; }
    .impact + .platform-line { margin-top: -8px; }
    .plat { font-size: 12px; padding: 0 6px; border: 1px solid var(--line); border-radius: 999px; white-space: nowrap; }
    .plat.all { border-color: transparent; padding: 0; color: var(--muted); }
    .plat.no-ci { border: 1px dashed var(--muted); }
    .plat.risk { color: var(--med); border-color: color-mix(in srgb, var(--med) 45%, transparent); }
    table.summary td.plat-cell { line-height: 1.9; min-width: 10.5em; }
    .controls button.hide-plat { background: var(--muted); border-color: var(--muted); color: var(--card); }
    .controls button.hide-plat.no-ci { border-style: dashed; border-color: var(--fg); }
    .controls button.hide-plat[aria-pressed="true"] { background: var(--card); color: var(--muted); }
    .controls .n-of { font-weight: 400; font-size: 11px; opacity: .8; }
    table.summary th.cat, table.summary td.n:not(.github) { width: 3.4em; padding-left: 2px; padding-right: 2px; text-align: center; }
    table.summary th.cat .tag { margin: 0; text-transform: none; letter-spacing: 0; font-size: 13px; }
    table.summary th[aria-sort] { color: var(--fg); }
    table.summary th[aria-sort="ascending"]::after { content: " \25B2"; font-size: 9px; }
    table.summary th[aria-sort="descending"]::after { content: " \25BC"; font-size: 9px; }
    .who .name { color: var(--muted); font-size: 13px; }
    .count { display: inline-block; min-width: 1.8em; padding: 0 5px; border-radius: 999px; font-weight: 700; color: var(--card); background: var(--cat); }
    .zero { color: var(--muted); opacity: .5; }
    .pr { background: var(--card); border: 1px solid var(--line); border-radius: 10px; padding: 16px 20px; margin-bottom: 16px; }
    .pr h2 { font-size: 18px; margin: 0 0 4px; }
    details.pr:not([open]) { padding-top: 8px; padding-bottom: 8px; margin-bottom: 6px; }
    details.pr > summary { cursor: pointer; }
    details.pr > summary h2 { display: inline; }
    details.pr[open] > summary { margin-bottom: 4px; }
    .meta, .links { color: var(--muted); font-size: 13px; margin-bottom: 6px; }
    .links a, .meta a { color: var(--fg); }
    .state { display: inline-block; font-size: 11px; font-weight: 600; padding: 1px 7px; border-radius: 999px; border: 1px solid currentColor; margin-left: 6px; vertical-align: 2px; white-space: nowrap; }
    .state.open { color: var(--comment); } .state.merged { color: var(--doc); } .state.closed, .state.draft { color: var(--muted); }
    .state.approved { color: var(--card); background: var(--comment); border-color: var(--comment); } .state.changes { color: var(--med); }
    .state.newer { color: var(--med); }
    p.newer { color: var(--med); font-size: 14px; margin: 0 0 6px; max-width: none; }
    .what { margin: 6px 0 10px; }
    .verdict { margin: 0 0 6px; font-weight: 600; }
    ul.findings { list-style: none; padding: 0; margin: 8px 0 0; columns: 30em; column-gap: 32px; }
    ul.findings > li { padding: 7px 0 7px 12px; border-left: 3px solid var(--cat, var(--line)); margin: 0 0 12px; break-inside: avoid; }
    .tag { display: inline-block; font-size: 11px; font-weight: 700; text-transform: uppercase; letter-spacing: .04em; margin-right: 6px; color: var(--cat); }
    .sev { font-size: 11px; font-weight: 600; padding: 0 6px; border-radius: 4px; border: 1px solid currentColor; margin-right: 6px; }
    .sev.high { color: var(--high); } .sev.med { color: var(--med); } .sev.low { color: var(--low); }
    .intro .sev { margin-right: 0; }
    main .intro.banner p { margin: 0 0 10px; break-inside: avoid; }
    .intro.banner strong { display: block; font-size: 12px; text-transform: uppercase; letter-spacing: .04em; color: var(--muted); }
    .legend-tags { display: flex; flex-wrap: wrap; gap: 4px 8px; }
    .legend-tags .tag { margin: 0; white-space: nowrap; padding: 1px 8px; border-radius: 999px; color: var(--card); background: var(--cat); }
    .clean { color: var(--muted); font-style: italic; margin: 6px 0 0; }
    footer { color: var(--muted); font-size: 13px; margin-top: 32px; }
    @media (max-width: 1100px) { .table-wrap { overflow-x: auto; } }
    @media (max-width: 760px) {
      main { padding: 20px 12px 60px; }
      h1 { font-size: 22px; }
      table.summary .who, table.summary .opened, table.summary .st, table.summary .plat-cell { display: none; }
      .prompt-layout { grid-template-columns: minmax(0, 1fr); }
      .source .mark { width: 32px; height: 32px; }
    }
    END
$style .= join "", map category_style($_), @category_order;

sub category_style ($category) {
    return ".tag.$category, .count.$category, .hide-cat.$category,"
      . " ul.findings > li.$category { --cat: var(--$category); }\n";
}

my $script = <<~'END';
    function apply() {
        const boxes = [...document.querySelectorAll("button[data-cat]")];
        const shown = new Set(boxes.filter(b => b.getAttribute("aria-pressed") !== "true").map(b => b.dataset.cat));
        for (const toggle of document.querySelectorAll("button[data-all]")) {
            const row = [...toggle.parentNode.querySelectorAll("button.hide-cat")], off = row.filter(isHidden).length;
            toggle.setAttribute("aria-pressed", !off ? "true" : off === row.length ? "false" : "mixed");
        }
        const openOnly = document.querySelector("#open-only")?.checked;
        const picked = id => [...(document.querySelector(id)?.selectedOptions ?? [])].map(option => option.value);
        const shownAuthors = picked("#show-authors"), hiddenAuthors = picked("#hide-authors");
        document.querySelector("#author-feeds")?.replaceChildren(...shownAuthors.map(authorFeed));
        // A pull request shows while at least one of its categories is on, like
        // with the platform tags; one without findings has the category "none".
        const hiddenCats = new Set([...document.querySelectorAll("button[data-hide][aria-pressed=true]")].map(b => b.dataset.hide));
        const hiddenPlats = new Set(platformButtons().filter(isHidden).map(b => b.dataset.plat));
        for (const toggle of document.querySelectorAll("button[data-plat-all], button[data-plat-group]")) {
            const members = platformButtons(toggle.dataset.platGroup), off = members.filter(isHidden).length;
            toggle.setAttribute("aria-pressed", !off ? "true" : off === members.length ? "false" : "mixed");
        }
        for (const li of document.querySelectorAll("li[data-cat]"))
            li.hidden = !shown.has(li.dataset.cat);
        for (const el of document.querySelectorAll("[data-state]"))
            el.hidden = (openOnly && el.dataset.state !== "open")
                || (shownAuthors.length > 0 && !shownAuthors.includes(el.dataset.author))
                || hiddenAuthors.includes(el.dataset.author)
                || (hiddenCats.size > 0 && el.dataset.cats !== undefined && !el.dataset.cats.split(" ").some(cat => !hiddenCats.has(cat)))
                || (hiddenPlats.size > 0 && !el.dataset.platforms?.split(" ").some(tag => tag && !hiddenPlats.has(tag)));
        limitRows();
        for (const card of document.querySelectorAll(".pr")) {
            const note = card.querySelector(".all-hidden");
            if (note) note.hidden = card.querySelectorAll("li[data-cat]:not([hidden])").length > 0;
        }
    }
    // Platform tag buttons are pressed while their tag is hidden, like the
    // category buttons; a group button stands for the tags in data-plat-group.
    const isHidden = button => button.getAttribute("aria-pressed") === "true";
    const platformButtons = group => [...document.querySelectorAll("button[data-plat]")]
        .filter(b => !group || group.split(" ").includes(b.dataset.plat));
    const authorFeed = login => {
        const link = document.createElement("a");
        link.href = `authors/${encodeURIComponent(login)}.atom`;
        link.title = `LLM reviews of Perl5 pull requests by @${login}, as an Atom feed`;
        link.textContent = `feed of @${login}`;
        return link;
    };
    document.addEventListener("change", apply);
    // Only the index loads Tom Select. Picked authors show as their login alone,
    // while the list shows the name and count too.
    if (window.TomSelect)
        for (const select of document.querySelectorAll(".controls select[multiple]"))
            new TomSelect(select, {
                plugins: ["remove_button"], maxOptions: null, onChange: apply,
                render: { item: (data, escape) => `<div>@${escape(data.value)}</div>` },
            });
    document.addEventListener("click", event => {
        const hide = event.target.closest("button.hide-cat, button.hide-plat");
        // The first click on a category while all in its row are on turns the
        // others off, so that a single click shows just that category.
        const row = hide?.matches(".hide-cat") ? [...hide.parentNode.querySelectorAll("button.hide-cat")] : [];
        if (row.length && !row.some(isHidden)) {
            for (const button of row) button.setAttribute("aria-pressed", button === hide ? "false" : "true");
            return apply();
        }
        if (hide) {
            hide.setAttribute("aria-pressed", isHidden(hide) ? "false" : "true");
            return apply();
        }
        const platformToggle = event.target.closest("button[data-plat-all], button[data-plat-group]");
        if (platformToggle) {
            const hideAll = platformToggle.getAttribute("aria-pressed") === "true";
            for (const button of platformButtons(platformToggle.dataset.platGroup))
                button.setAttribute("aria-pressed", hideAll ? "true" : "false");
            return apply();
        }
        const toggle = event.target.closest("button[data-all]");
        if (!toggle) return;
        const on = toggle.getAttribute("aria-pressed") !== "true";
        for (const button of toggle.parentNode.querySelectorAll("button.hide-cat"))
            button.setAttribute("aria-pressed", on ? "false" : "true");
        apply();
    });
    const table = document.querySelector("table.summary");
    if (table) table.tHead.addEventListener("click", event => {
        const th = event.target.closest("th"), column = th.cellIndex, numeric = th.dataset.numeric;
        const direction = th.getAttribute("aria-sort") === "ascending" ? "descending" : "ascending";
        for (const other of th.parentNode.cells) other.removeAttribute("aria-sort");
        th.setAttribute("aria-sort", direction);
        const key = row => row.cells[column].dataset.sort ?? row.cells[column].textContent;
        const rows = [...table.tBodies[0].rows].sort((a, b) => numeric ? key(a) - key(b) : key(a).localeCompare(key(b)));
        if (direction === "descending") rows.reverse();
        table.tBodies[0].append(...rows);
        limitRows();
    });
    const more = document.querySelector("#more"), allRows = document.querySelector("#all-rows"), step = 25;
    const toBottom = document.querySelector("#to-bottom");
    // Catches errors from localStorage, which throws where the browser blocks storage; the choice then isn't kept.
    const stored = () => { try { return localStorage.getItem("rows") === "all"; } catch { return false; } };
    const store = all => { try { all ? localStorage.setItem("rows", "all") : localStorage.removeItem("rows"); } catch {} };
    let limit = stored() ? Infinity : step;
    function limitRows() {
        if (!more) return;
        const rows = [...table.tBodies[0].rows].filter(row => !row.hidden);
        rows.forEach((row, index) => row.classList.toggle("beyond", index >= limit));
        const left = rows.length - limit;
        more.hidden = left <= 0;
        more.textContent = `show ${Math.min(left, step)} more (${left} not shown)`;
        allRows.hidden = toBottom.hidden = rows.length <= step;
        allRows.textContent = limit === Infinity ? `show ${step} at a time` : "show all";
    }
    if (more) {
        more.addEventListener("click", () => { limit += step; limitRows(); });
        allRows.addEventListener("click", () => {
            limit = limit === Infinity ? step : Infinity;
            store(limit === Infinity);
            limitRows();
            if (limit === step) toBottom.parentNode.scrollIntoView();
        });
        toBottom.addEventListener("click", () => allRows.scrollIntoView({ block: "center" }));
    }
    limitRows();
    const fullTime = date => date.toLocaleString([], { dateStyle: "long", timeStyle: "short", hourCycle: "h23" });
    const pipeline = document.querySelector("#pipeline");
    if (pipeline) {
        let status, space;
        const clock = date => date.toLocaleTimeString([], { hour: "2-digit", minute: "2-digit", hourCycle: "h23" });
        const utcClock = date => date.toLocaleTimeString([], { hour: "2-digit", minute: "2-digit", hourCycle: "h23", timeZone: "UTC" });
        const span = ms => {
            const seconds = Math.max(0, Math.round(ms / 1000));
            const [unit, part, name] = seconds >= 86400 ? [86400, 3600, "d"] : seconds >= 3600 ? [3600, 60, "h"] : [60, 1, "m"];
            return `${Math.floor(seconds / unit)}:${String(Math.floor(seconds % unit / part)).padStart(2, "0")} ${name}`;
        };
        const ago = iso => `${span(Date.now() - new Date(iso))} ago`;
        const nextTick = after => {
            const step = status.schedule_minutes * 60000;
            return new Date(Math.floor(after / step + 1) * step);
        };
        const item = (label, main, detail, warn) => {
            const li = document.createElement("li"), strong = document.createElement("strong");
            strong.textContent = label;
            li.append(strong, main);
            if (detail?.length) {
                const small = document.createElement("span");
                small.className = "detail";
                small.append(...[].concat(detail));
                li.append(small);
            }
            if (warn) li.className = "warn";
            return li;
        };
        const hinted = (text, title, className) => {
            const element = document.createElement("span");
            if (className) element.className = className;
            element.textContent = text;
            element.title = title;
            return element;
        };
        const inTime = date => hinted(`in ${span(date - Date.now())}`, fullTime(date));
        const kinds = { review: "Reviewing", second: "Second review", merge: "Merging", consolidate: "Consolidating", impact: "Rating impact", platforms: "Tagging" };
        const show = () => {
            if (!status) return;
            const run = status.run, check = status.github_check, typical = status.typical_review_seconds * 1000;
            const running = status.reviews_running.map(review => {
                const eta = review.eta ? new Date(review.eta) : null, late = eta && eta < Date.now();
                return item(kinds[review.kind], hinted(`#${review.number} ${review.title ?? ""}`, review.title ?? "", "title"),
                    !eta ? `started ${ago(review.started_at)}`
                    : late ? `${span(Date.now() - new Date(review.started_at))}, usually ${span(typical)}`
                    : `about ${span(eta - Date.now())} left`);
            });
            // Every scheduled run rewrites pipeline.json, so a file older than
            // three runs means the pipeline stopped or can't write, for example
            // because the disk is full, and the other lines are outdated.
            if (Date.now() - new Date(status.generated_at) > 3 * status.schedule_minutes * 60000)
                running.unshift(item("Status", `updated ${ago(status.generated_at)}`, "pipeline may be stuck", true));
            // Each list in the columns always has two lines, also when there is
            // nothing to report, so that the columns stay equally long. Lines
            // that come and go belong in "running", which has the full width.
            const lists = {
                now: [item("Time now", clock(new Date()), `${utcClock(new Date())} UTC`), githubItem(check)],
                run: runItems(run),
                last: [status.last_review
                    ? item("Last review", `#${status.last_review.number}`, ago(status.last_review.reviewed_at))
                    : noneItem("Last review"), spaceItem()],
                reviews: [
                    stepItem("Queue", status.waiting, "waiting", status.waiting && queueDetail()),
                    stepItem("Second review", status.reviewed_once, "to do", "after the first ones")],
                merges: [
                    stepItem("Merge", status.unmerged, "to merge", "after the second review"),
                    stepItem("Consolidation", status.unconsolidated, "to do",
                        [hinted("after the merge", "For pushes to reviewed pull requests.")])],
                ratings: [
                    stepItem("Impact", status.unrated, "to rate", "after the merge"),
                    stepItem("Platforms", status.untagged, "to tag", "after the impact")],
                running,
            };
            for (const [name, items] of Object.entries(lists)) sync(pipeline.querySelector(`ul.${name}`), items);
        };
        const githubItem = check =>
            !check ? item("GitHub", "not checked yet")
            : check.ok ? item("GitHub", `checked ${ago(check.at)}`, `${check.queued} new`)
            : item("GitHub", `check failed ${ago(check.at)}`, [hinted(check.error, check.error)], true);
        const runItems = run => {
            if (run.state === "running")
                return [item("Run", `${run.phase} step`, `started ${ago(run.run_started_at)}`), item("Next check", nextCheckWhileRunning(run.phase))];
            const next = nextTick(Date.now()), failed = run.finished_at && run.result !== "ok";
            return [
                failed ? item("Last run", `FAILED ${ago(run.finished_at)}`, "", true)
                : run.finished_at ? item("Last run", `finished ${ago(run.finished_at)}`)
                : noneItem("Last run"),
                item("Next check", `in ${span(next - Date.now())}`, clock(next))];
        };
        const noneItem = label => {
            const li = item(label, "none");
            li.className = "none";
            return li;
        };
        const stepItem = (label, count, unit, detail) => count ? item(label, `${count} ${unit}`, detail) : noneItem(label);
        const size = bytes => bytes >= 1e9 ? `${(bytes / 1e9).toFixed(1)} GB` : `${Math.round(bytes / 1e6)} MB`;
        const spaceItem = () => {
            if (!space) return item("Spacetime Left", "not measured yet");
            const change = space.bytes_per_day, full = space.full_at && new Date(space.full_at);
            const estimate = space.estimate_from ? `The first estimate comes on ${fullTime(new Date(space.estimate_from))}.`
                : Math.abs(change) < 5e5 ? "It isn't changing."
                : change > 0 ? `It gains ${size(change)} a day.`
                : `It loses ${size(-change)} a day, and is full ${full ? `around ${fullTime(full)}` : "in more than 10 years"}.`;
            const left = hinted(full ? span(full - Date.now()) : "\u267e\ufe0f",
                `Space has ${size(space.free_bytes).replace(" GB", "")} of ${size(space.size_bytes)} left.\n${estimate}\nMeasured on ${fullTime(new Date(space.measured_at))}.`);
            return item("Spacetime Left", left, "", full && full - Date.now() < 30 * 86400000 || space.free_bytes < space.size_bytes / 10);
        };
        // A run fetches before each review, and after its last review renders,
        // posts and ends, so in those steps the next check comes at the latest
        // with the next scheduled run.
        const nextCheckWhileRunning = phase =>
            phase === "fetch" ? "now"
            : phase === "review" ? "after the current step"
            : `within ${span(nextTick(Date.now()) - Date.now())}`;
        const queueDetail = () => {
            const left = Math.min(status.waiting, status.reviews_left);
            const limited = text => hinted(text, `At most ${status.review_limit} reviews start in 24 hours.`);
            const next = status.next_review_slot_at && new Date(status.next_review_slot_at);
            if (!left) return [limited("limit reached"), ", next ", inTime(next)];
            if (left < status.waiting) return next ? [limited(`${left} now`), ", the next ", inTime(next)] : [limited(`${left} now`)];
            return status.typical_review_seconds && status.run.state === "running"
                ? `done around ${clock(new Date(Date.now() + left * status.typical_review_seconds * 1000))}` : "";
        };
        // Updates the shown lines in place where their shape stays the same,
        // because the panel is rebuilt every second, and a replaced element
        // closes its tooltip.
        const sync = (list, items) => {
            if (list.children.length !== items.length) return list.replaceChildren(...items);
            items.forEach((li, i) => patch(list.children[i], li));
        };
        const patch = (was, now) => {
            if (was.isEqualNode(now)) return;
            if (was.nodeType === Node.TEXT_NODE && now.nodeType === Node.TEXT_NODE) return void (was.data = now.data);
            if (was.nodeName !== now.nodeName || was.childNodes.length !== now.childNodes.length) return was.replaceWith(now);
            for (const name of was.getAttributeNames()) if (!now.hasAttribute(name)) was.removeAttribute(name);
            for (const name of now.getAttributeNames()) {
                // Leaves the hover text alone while it is shown, because browsers
                // hide it and show it again when it is set.
                if (name === "title" && was.matches(":hover")) continue;
                was.setAttribute(name, now.getAttribute(name));
            }
            [...now.childNodes].forEach((node, i) => patch(was.childNodes[i], node));
        };
        const load = (file, use) => fetch(file, { cache: "no-store" }).then(response => response.json()).then(use).catch(() => {});
        const loadStatus = () => load("pipeline.json", data => { status = data; show(); });
        const loadSpace = () => load("disk-space.json", data => { space = data; show(); });
        loadStatus();
        loadSpace();
        setInterval(loadStatus, 20000);
        setInterval(loadSpace, 60000);
        setInterval(show, 1000);
    }
    const relative = iso => {
        const minutes = Math.round((Date.now() - new Date(iso)) / 60000), hours = Math.round(minutes / 60);
        const days = Math.round(hours / 24);
        if (minutes < 2) return "just now";
        if (minutes < 60) return `${minutes} min ago`;
        if (hours < 24) return `${hours} h ago`;
        if (days < 2) return "yesterday";
        if (days < 14) return `${days} days ago`;
        if (days < 60) return `${Math.round(days / 7)} weeks ago`;
        return `${Math.round(days / 30)} months ago`;
    };
    const relabel = () => {
        for (const time of document.querySelectorAll("time[datetime]")) {
            time.title = fullTime(new Date(time.dateTime));
            time.textContent = relative(time.dateTime);
        }
    };
    relabel();
    setInterval(relabel, 60000);
    END

# Tom Select turns the author filters into multi-selects with a search field. It
# is inlined like the page's own script, because the Content-Security-Policy
# allows no script from files, and without its source map line, which points at
# a file that isn't there.
my $tom_select = path(__FILE__)->absolute->parent(3)->child(qw( vendor tom-select ));
my $tom_select_script =
  $tom_select->child("tom-select.complete.min.js")->slurp_utf8 =~
  s{^//# sourceMappingURL=.*\n?}{}mr;
my $tom_select_style =
  $tom_select->child("tom-select.min.css")->slurp_utf8 =~ s{/\*# sourceMappingURL=.*?\*/\s*}{}r;

# Makes Tom Select's controls look like the page's other filter buttons.
my $picker_style = <<~'END';
    .controls .ts-wrapper { min-width: 13em; max-width: 30em; }
    .controls .ts-control { font-size: 13px; padding: 2px 8px; min-height: 0; border: 1px solid var(--line); border-radius: 14px; background: var(--card); color: inherit; }
    .controls .ts-wrapper.focus .ts-control, .controls .ts-control:hover { border-color: currentColor; box-shadow: none; }
    .controls .ts-control input { font-size: 13px; color: inherit; }
    .controls .ts-control input::placeholder { color: var(--muted); }
    .controls .ts-wrapper.multi .ts-control > .item { font-size: 13px; margin: 1px 4px 1px 0; padding: 0 2px 0 8px; border: 0; border-radius: 999px; background: color-mix(in srgb, var(--line) 70%, transparent); color: inherit; }
    .controls .ts-wrapper.plugin-remove_button .item .remove { border-left: 0; color: var(--muted); }
    .controls .ts-wrapper.plugin-remove_button .item .remove:hover { background: none; color: inherit; }
    .controls .ts-dropdown { font-size: 13px; border: 1px solid var(--line); border-radius: 8px; background: var(--card); color: var(--fg); margin-top: 4px; }
    .controls .ts-dropdown .active { background: color-mix(in srgb, var(--line) 70%, transparent); color: inherit; }
    .controls .ts-dropdown [data-selectable] .highlight { background: none; font-weight: bold; }
    END

sub page ( $title, $body, %options ) {
    my @scripts = ( $options{pickers} ? $tom_select_script : (), $script );
    my $csp =
      "default-src 'none'; connect-src 'self'; style-src 'unsafe-inline'; script-src " . join " ",
      map "'sha256-${\ sha256_base64( encode_utf8($_) ) }='", @scripts;
    my $styles = join "", map "<style>$_</style>\n",
      $options{pickers} ? ( $tom_select_style, $picker_style ) : ();
    my $script_tags = join "\n", map "<script>$_</script>", @scripts;
    my $feed_links  = join "",   map feed_link_tag( $_->@* ), ( $options{feeds} // [] )->@*;
    return <<~"END";
    <!DOCTYPE html>
    <html lang="en">
    <head>
    <meta charset="utf-8">
    <meta name="viewport" content="width=device-width, initial-scale=1">
    <meta http-equiv="Content-Security-Policy" content="$csp">
    <meta name="robots" content="noindex">
    <title>${\ h($title) }</title>
    $feed_links<style>$style</style>
    $styles<noscript><style>.controls { display: none; } table.summary th { cursor: auto; }</style></noscript>
    </head>
    <body>
    <main>
    $body
    </main>
    $script_tags
    </body>
    </html>
    END
}

sub feed_link_tag ( $title, $href ) {
    return qq(<link rel="alternate" type="application/atom+xml")
      . qq( title="${\ h($title) }" href="${\ h($href) }">\n);
}

sub expiry_html ($config) {
    my @warnings = expiry_warnings($config);
    return "" if not @warnings;
    return
        qq(<div class="expiry">\n)
      . join( "", map "<p>${\ h( $_->{message} ) }</p>\n", @warnings )
      . "</div>\n";
}

# GitHub's mark from Primer Octicons 19.43.0 (MIT), inline so the CSP needs no img-src.
my $github_mark = <<~'END';
    <svg class="mark" viewBox="0 0 24 24" aria-hidden="true"><path d="M10.226 17.284c-2.965-.36-5.054-2.493-5.054-5.256 0-1.123.404-2.336 1.078-3.144-.292-.741-.247-2.314.09-2.965.898-.112 2.111.36 2.83 1.01.853-.269 1.752-.404 2.853-.404 1.1 0 1.999.135 2.807.382.696-.629 1.932-1.1 2.83-.988.315.606.36 2.179.067 2.942.72.854 1.101 2 1.101 3.167 0 2.763-2.089 4.852-5.098 5.234.763.494 1.28 1.572 1.28 2.807v2.336c0 .674.561 1.056 1.235.786 4.066-1.55 7.255-5.615 7.255-10.646C23.5 6.188 18.334 1 11.978 1 5.62 1 .5 6.188.5 12.545c0 4.986 3.167 9.12 7.435 10.669.606.225 1.19-.18 1.19-.786V20.63a2.9 2.9 0 0 1-1.078.224c-1.483 0-2.359-.808-2.987-2.313-.247-.607-.517-.966-1.034-1.033-.27-.023-.359-.135-.359-.27 0-.27.45-.471.898-.471.652 0 1.213.404 1.797 1.235.45.651.921.943 1.483.943.561 0 .92-.202 1.437-.719.382-.381.674-.718.944-.943"/></svg>
    END

sub intro ( $config, $root, $cost, @revisions ) {
    my %seen;
    my $writers = join " or ", grep !$seen{$_}++, map $_->{model_name},
      grep $_->{model_id}, @revisions;
    my $code   = h( $config->{code_url} );
    my $legend = join " ", map legend_entry($_), @category_order;
    return expiry_html($config) . <<~"END";
    <div class="intro banner">
    <p>These reports are written by ${\ h( $writers || "an LLM" ) } from each pull request's description, commits,
    discussion and diff, with read access to a checkout of blead. They may be wrong, and nothing in them is
    a requirement of the Perl project: use them or ignore them as you see fit.</p>
    <p><strong>Prompt</strong> Every push is reviewed twice from the same prompt. A second prompt checks the
    findings of both reviews and merges them into one. After a push to a reviewed pull request, a third one
    checks the findings of the previous report against the new code and keeps those that are still there.
    Two more rate the impact and tag the platforms. A new report shows the first review until the merged
    one is ready, and older ones, up to 2026-12-20, come from a single review. The prompts are shown in
    full, together with what Claude Code is allowed to read, on the
    <a href="${root}prompt.html">prompt page</a>.</p>
    <p><strong>Coverage</strong> Every open pull request is reviewed, drafts included, and again after
    each push that changes its diff. Pushes to reviewed pull requests come first, the longest waiting
    first, then new pull requests, the newest first. At most $config->{max_reviews_per_day} pushes
    get a review in any 24 hours, so new ones may wait a while. Christian Walde (Mithaldu) pays for them
    through a Claude subscription.</p>
    ${\ cost_html($cost) }<p><strong>Categories</strong> <span class="legend-tags">$legend</span></p>
    <p><strong>Severity</strong> <span class="sev high">high</span> <span class="sev med">med</span>
    <span class="sev low">low</span><br>How much the LLM thinks a finding matters.</p>
    <p><strong>Score</strong> The work left before merging, estimated from the findings and the size of
    the diff. Lower is closer to mergeable.</p>
    <p><strong>Impact</strong> How much the LLM thinks Perl users would care about the change, from 0
    (nobody would notice) to 10 (almost everyone would).</p>
    <p><strong>Platforms</strong> The platforms or compilers that the LLM thinks a change is limited to, or
    <span class="plat all">all</span>. A question mark, as in <span class="plat risk">Windows?</span>,
    marks a platform that the change might break, and a dashed outline, as in
    <span class="plat no-ci">VMS</span>, one that perl5's CI doesn't build on.</p>
    </div>
    <div class="source">
    $github_mark
    <p class="source-text"><strong>Source code, bug reports and questions</strong><br>
    The code that fetches, reviews and publishes these reports is public. Problems with a report, ideas
    and requests for help go to its issue tracker.</p>
    <p class="source-links"><a class="button" href="$code">Source on GitHub</a> <a class="button" href="$code/issues">Report a problem or ask</a></p>
    </div>
    END
}

sub cost_html ($cost) {
    return "" if not $cost->{runs} or not $cost->{pull_requests};
    my $total    = sprintf "%.0f", $cost->{usd};
    my $per_pull = sprintf "%.2f", $cost->{usd} / $cost->{pull_requests};
    return <<~"END";
    <p><strong>Cost</strong> Claude Code reports what each run would cost at API prices. The
    $cost->{runs} runs so far, reviews and follow-ups together, come to about \$$total, or
    \$$per_pull per pull request.</p>
    END
}

sub legend_entry ($category) { qq(<span class="tag $category">$categories{$category}</span>) }

sub finding_filters {
    my $boxes = join "\n", map category_button( cat => $_ ), @category_order;
    return <<~"END";
    <div class="controls">
    <strong>Show findings:</strong>
    ${\ all_categories_button() }
    $boxes
    </div>
    END
}

sub all_categories_button () {
    return qq(<button type="button" data-all aria-pressed="true")
      . qq( title="turn all categories on or off">all</button>);
}

sub category_button ( $attribute, $category ) {
    return qq(<button type="button" class="hide-cat $category" data-$attribute="$category")
      . qq( aria-pressed="false">$categories{$category}</button>);
}

sub report_filters (@reports) {
    my ( %count, %name );
    for my $report ( grep $_->{author}, @reports ) {
        $count{ $report->{author} }++;
        $name{ $report->{author} } //= $report->{author_name};
    }
    my $options = join "\n", map author_option( $_, $name{$_}, $count{$_} ),
      sort { lc $a cmp lc $b } keys %count;
    my $open_only =
      ( grep $_->{state} =~ /\A(?:closed|merged)\z/, @reports )
      ? qq(<label><input type="checkbox" id="open-only"> open pull requests only</label>)
      : "";
    return <<~"END";
    <div class="controls">
    <strong>Show:</strong>
    <select id="show-authors" multiple placeholder="only these authors&hellip;" aria-label="show only pull requests by these authors">
    $options
    </select>
    <select id="hide-authors" multiple placeholder="hide authors&hellip;" aria-label="hide pull requests by these authors">
    $options
    </select>
    <span id="author-feeds"></span>
    $open_only
    </div>
    ${\ platform_filters(@reports) }<div class="controls">
    <strong>Pull requests with:</strong>
    ${\ all_categories_button() }
    <button type="button" class="hide-cat none" data-hide="none" aria-pressed="false">no findings</button>
    ${\ join "\n", map category_button( hide => $_ ), @category_order }
    <button type="button" id="to-bottom" hidden>jump to bottom</button>
    </div>
    END
}

sub platform_filters (@reports) {
    my %count;
    $count{$_}++ for map platform_tag_list( $_->{revisions}[0]{platforms} ), @reports;
    return "" if not %count;
    my @tags    = grep $count{$_}, @platform_tags;
    my $buttons = join "\n", map platform_button( $_, $count{$_} ), @tags;
    my $no_ci   = join " ",  grep $without_ci{$_}, @tags;
    my $group =
      $no_ci
      ? qq(<button type="button" data-plat-group="$no_ci" aria-pressed="true")
      . qq( title="turn the tags of platforms without perl5 CI on or off">no CI</button>\n)
      : "";
    return <<~"END";
    <div class="controls">
    <strong title="Shows the pull requests with at least one tag that is on. A platform that a change might break counts as one of its tags.">Platforms:</strong>
    <button type="button" data-plat-all aria-pressed="true" title="turn all platform tags on or off">all tags</button>
    $group$buttons
    </div>
    END
}

sub platform_tag_list ($tags) { map( ( $tags->{$_} // [] )->@*, qw( platforms at_risk ) ) }

sub platform_button ( $tag, $count ) {
    my $label = $tag eq "all"     ? "cross-platform"  : $platform_labels{$tag};
    my $class = $without_ci{$tag} ? "hide-plat no-ci" : "hide-plat";
    return qq(<button type="button" class="$class" data-plat="$tag" aria-pressed="false">)
      . qq($label <span class="n-of">$count</span></button>);
}

sub author_option ( $login, $name, $count ) {
    my $label = "\@$login" . ( $name ? ", $name" : "" ) . " ($count)";
    return qq(<option value="${\ h($login) }">${\ h($label) }</option>);
}

sub author_html ($report) {
    return "?" if not $report->{author};
    my $login = h( $report->{author} );
    my $link  = qq(<a class="user" href="https://github.com/$login">\@$login</a>);
    return $link if not $report->{author_name};
    return qq($link <span class="name">${\ h( $report->{author_name} ) }</span>);
}

sub size ($report) {
    return "" if not defined $report->{additions};
    my $files = $report->{changed_files} == 1 ? "file" : "files";
    return "+$report->{additions} / &minus;$report->{deletions}, $report->{changed_files} $files";
}

# Folds the cards on the index to their title line, because the index holds one
# for every pull request; the report pages show theirs open.
sub card ( $report, $on_index ) {
    my $latest = $report->{revisions}[0];
    my $review = $latest->{review};
    my $state  = h( $report->{state} );
    my $author = h( $report->{author} // "" );
    my $blead = $latest->{blead_sha} ? ", blead at " . h( substr $latest->{blead_sha}, 0, 10 ) : "";
    my $omitted = ( $report->{omitted_files} // [] )->@*;
    my $without = $omitted ? ", without $omitted files from CPAN or generated" : "";
    my $meta    = join " &middot; ", grep length,
      author_html($report) . author_feed_html( $report, $on_index ? "" : "../" ),
      ( $report->{created_at} ? "opened " . opened($report) : "" ), size($report);
    my $verdict =
      length( $review->{verdict} // "" )
      ? qq(<p class="verdict">${\ inline_html( $review->{verdict} ) }</p>)
      : "";
    my $report_html =
      $on_index ? qq(<a href="pr/$report->{number}.html">report page</a> &middot; ) : "";
    my $attributes =
        qq(class="pr" id="pr$report->{number}" data-author="$author" data-state="$state")
      . qq( data-platforms="${\ platforms_attribute( $latest->{platforms} ) }");
    my $heading =
      qq(<h2>#$report->{number} ${\ h( $report->{title} ) }${\ state_badge($report) }</h2>);
    my ( $start, $end ) =
      $on_index
      ? ( qq(<details $attributes>\n<summary>$heading</summary>), "</details>" )
      : ( qq(<section $attributes>\n$heading), "</section>" );
    return <<~"END";
    $start
    <div class="meta">$meta</div>
    <div class="links">${report_html}<a href="${\ h( $report->{url} ) }">pull request on GitHub &#8599;</a>
    &middot; commit ${\ commit_link( $report, $latest->{sha} ) } reviewed ${\ display_time( $latest->{reviewed_at} ) }$blead$without</div>
    ${\ newer_head_html($report) }<p class="what">${\ inline_html( $review->{summary} ) }</p>
    $verdict
    ${\ impact_html( $latest->{impact} ) }${\ platforms_html( $latest->{platforms} ) }${\ findings_html( $latest ) }
    $end
    END
}

sub author_feed_html ( $report, $root ) {
    return "" if not $report->{author};
    my ( $title, $href ) = author_feed( $root, $report )->@*;
    return qq{ (<a class="feed" href="${\ h($href) }"}
      . qq{ title="${\ h($title) }, as an Atom feed">feed</a>)};
}

sub commit_link ( $report, $sha ) {
    my $short = h( substr $sha, 0, 10 );
    return $short if not $report->{url};
    return qq(<a href="${\ h("$report->{url}/commits/$sha") }">$short</a>);
}

sub newer_head_html ($report) {
    my $newer = $report->{newer_head};
    return "" if not $newer;
    my $commit = commit_link( $report, $newer->{sha} );
    return qq(<p class="newer">The newer push $commit has the same changes as the reviewed one,)
      . qq( so it isn't reviewed again.</p>\n)
      if $newer->{same_changes};
    my $at = $newer->{seen_at} ? " at " . display_time( $newer->{seen_at} ) : "";
    return qq(<p class="newer">A newer push, $commit$at, isn't reviewed yet,)
      . qq( so this review may be outdated.</p>\n);
}

my %decision_labels = ( APPROVED => "approved", CHANGES_REQUESTED => "changes requested" );
my %decision_class  = ( APPROVED => "approved", CHANGES_REQUESTED => "changes" );

# Shows open drafts as "draft", and other open pull requests with GitHub's review
# decision where there is one, while their data-state stays "open", so that the
# filter for open pull requests keeps them.
sub state_badge ($report) {
    my $state = h( $report->{state} );
    return qq(<span class="state $state">$state</span>) if $state ne "open";
    return qq(<span class="state draft">draft</span>)   if $report->{draft};
    my $decision = $report->{review_decision} // "";
    return qq(<span class="state open">open</span>) if not $decision_labels{$decision};
    return
        qq(<span class="state $decision_class{$decision}" title="${\ reviewers_title($report) }">)
      . qq($decision_labels{$decision}</span>);
}

sub reviewers_title ($report) {
    return h(
        join "; ",
        reviewers_by( "changes requested", $report->{changes_requested_by} ),
        reviewers_by( approved => $report->{approved_by} )
    );
}

sub reviewers_by ( $what, $logins ) {
    return if not $logins or not $logins->@*;
    return "$what by " . join ", ", map "\@$_", $logins->@*;
}

sub impact_html ($impact) {
    return "" if not defined $impact->{impact};
    return
qq(<p class="impact"><strong>Impact $impact->{impact}/10, ${\ impact_band( $impact->{impact} ) }:</strong> )
      . inline_html( $impact->{reason} )
      . "</p>\n";
}

sub platforms_html ($tags) {
    return "" if not $tags->{platforms};
    return
        qq(<p class="platform-line"><strong>Platforms</strong> ${\ platform_chips($tags) } )
      . inline_html( $tags->{reason} )
      . ci_note($tags)
      . "</p>\n";
}

sub platform_chips ($tags) {
    return join " ", map( platform_chip( $_, 0 ), $tags->{platforms}->@* ),
      map platform_chip( $_, 1 ), ( $tags->{at_risk} // [] )->@*;
}

sub platform_chip ( $tag, $at_risk ) {
    my @classes = (
        "plat",
        $tag eq "all"     ? "all"   : (),
        $without_ci{$tag} ? "no-ci" : (),
        $at_risk          ? "risk"  : ()
    );
    return qq(<span class="@classes">$platform_labels{$tag}${\ ( $at_risk ? "?" : "" ) }</span>);
}

sub ci_note ($tags) {
    my @untested = map $platform_labels{$_}, grep $without_ci{$_}, platform_tag_list($tags);
    return "" if not @untested;
    return " perl5's CI doesn't build on " . join( ", ", @untested ) . ".";
}

sub platforms_attribute ($tags) { join " ", platform_tag_list($tags) }

sub findings_html ($revision) {
    my @findings = $revision->{review}{findings}->@*;
    return qq(<p class="clean">Not reviewed.</p>)    if $revision->{status} eq "too_large";
    return qq(<p class="clean">No issues found.</p>) if not @findings;
    my $items = join "", map finding_html($_), @findings;
    return qq(<ul class="findings">\n$items</ul>\n)    #
      . qq(<p class="clean all-hidden" hidden>All findings are hidden by the filters.</p>);
}

sub finding_html ($finding) {
    my ( $category, $severity ) = $finding->@{qw( category severity )};
    return
        qq(<li class="$category" data-cat="$category" data-sev="$severity">)
      . qq(<span class="tag $category">$categories{$category}</span><span class="sev $severity">$severity</span>)
      . inline_html( $finding->{text} )
      . "</li>\n";
}

sub report_page ( $config, $cost, $report ) {
    my $title = "#$report->{number}: " . ( $report->{title} // "" );
    my @feeds = ( all_reviews_feed("../"), $report->{author} ? author_feed( "../", $report ) : () );
    return page( "Perl5 PR $title", <<~"END", feeds => \@feeds );
    <p class="sub"><a href="../index.html">&larr; all reports</a></p>
    <h1>LLM Review of Perl5 Pull Request #$report->{number}</h1>
    ${\ intro( $config, "../", $cost, $report->{revisions}[0] ) }
    ${\ finding_filters() }
    ${\ card( $report, 0 ) }
    END
}

sub all_reviews_feed ($root) { [ "LLM reviews of all Perl5 pull requests", "${root}reviews.atom" ] }

sub author_feed ( $root, $report ) {
    return [
        "LLM reviews of Perl5 pull requests by \@$report->{author}",
        $root . author_feed_path( $report->{author} )
    ];
}

sub index_page ( $config, $cost, @reports ) {
    my $rows = join "", map table_row($_),
      sort { ( $b->{created_at} // "" ) cmp ( $a->{created_at} // "" ) } @reports;
    my $cards = join "", map card( $_, 1 ), @reports;
    my $heads = join "", map column_head($_), @category_order;
    my $score_title =
      "work left before merging, from the findings and the diff size: lower is closer to mergeable";
    my $impact_title = join "&#10;", "how much Perl users would care, from 0 to 10:",
      map "$_->[0]: $_->[1]", @impact_scale;
    my $platform_title = "the platforms or compilers a change is limited to, or all;&#10;"
      . "a question mark: it might break there;&#10;a dashed outline: perl5's CI doesn't build there";
    my @feeds = ( all_reviews_feed("") );
    return page( "LLM Reviews of Perl5 Pull Requests", <<~"END", pickers => 1, feeds => \@feeds );
    <h1>LLM Reviews of Perl5 Pull Requests</h1>
    <p class="sub">Updated ${\ display_time( now_iso() ) }. Also as <a href="index.json">JSON</a>.
    New reviews come as an <a href="reviews.atom">Atom feed</a>, and as one per author, linked next to
    their name.</p>
    ${\ stats_html( $config, @reports ) }
    <section class="pipeline" id="pipeline">
    <h2>Pipeline</h2>
    <div class="pipeline-columns">
    <ul class="now"><li>Live status in <a href="pipeline.json">pipeline.json</a></li></ul>
    <ul class="run"></ul>
    <ul class="last"></ul>
    <ul class="reviews"></ul>
    <ul class="merges"></ul>
    <ul class="ratings"></ul>
    </div>
    <ul class="running"></ul>
    </section>
    ${\ intro( $config, "", $cost, map $_->{revisions}[0], @reports ) }
    ${\ report_filters(@reports) }
    <div class="table-wrap">
    <table class="summary">
    <thead><tr><th data-numeric="1">GitHub</th><th>Report</th><th class="who">Author</th><th class="opened" aria-sort="descending">Opened</th><th class="st">State</th><th class="score" data-numeric="1" title="$score_title">Score</th><th class="score" data-numeric="1" title="$impact_title">Impact</th><th class="plat-cell" title="$platform_title">Platforms</th>$heads</tr></thead>
    <tbody>
    $rows</tbody>
    </table>
    <button type="button" class="button more" id="more" hidden>show more</button>
    <button type="button" class="button more" id="all-rows" hidden>show all</button>
    </div>
    ${\ finding_filters() }
    $cards
    <footer>Generated by perl5scanner with Claude Code. Findings are review notes, not verified bugs.</footer>
    END
}

sub stats_html ( $config, @reports ) {
    my $on_github = open_pull_count($config);
    my @open      = grep $_->{state} eq "open", @reports;
    my @scores    = sort { $a <=> $b } grep defined, map merge_score($_), @reports;
    my @stats     = (
        [ $on_github                                     => "pull requests open on GitHub" ],
        [ scalar @open                                   => "of them reviewed" ],
        [ $on_github - @open                             => "not reviewed yet" ],
        [ scalar( grep has_unreviewed_push($_), @open )  => "with a newer push not reviewed yet" ],
        [ scalar( grep has_stopper($_), @open )          => "with a show stopper" ],
        [ scalar( grep high_impact($_), @open )          => "with impact 5 or more" ],
        [ scalar( grep platform_specific($_), @open )    => "platform-specific" ],
        [ @scores ? $scores[ $#scores / 2 ] : "&middot;" => "median score" ],
        [ @reports - @open                               => "reviewed, then merged or closed" ],
    );
    return qq(<p class="stats">)    #
      . join( "", map "<span><b>$_->[0]</b>$_->[1]</span>", @stats ) . "</p>";
}

sub open_pull_count ($config) {
    my $prs = read_json( path( $config->{state_dir} )->child("prs.json"), {} );
    return scalar grep $_->{state} eq "open", values $prs->%*;
}

sub has_unreviewed_push ($report)    #
{ $report->{newer_head} and not $report->{newer_head}{same_changes} }
sub has_stopper ($report) { $report->{revisions}[0]{counts}{stopper} }
sub high_impact ($report) { ( $report->{revisions}[0]{impact}{impact} // 0 ) >= 5 }

sub platform_specific ($report)      #
{ grep $_ ne "all", ( $report->{revisions}[0]{platforms}{platforms} // [] )->@* }

sub prompt_page ($config) {
    my $prompt      = markdown_html( path( $config->{prompt} )->slurp_utf8 );
    my $merge       = markdown_html( path( $config->{merge_prompt} )->slurp_utf8 );
    my $consolidate = markdown_html( path( $config->{consolidate_prompt} )->slurp_utf8 );
    my $impact      = markdown_html( path( $config->{impact_prompt} )->slurp_utf8 );
    my $platforms   = markdown_html( path( $config->{platform_prompt} )->slurp_utf8 );
    my $settings    = h( path( $config->{claude_settings} )->slurp_utf8 );
    my $code        = h( $config->{code_url} );
    my $model       = h( $config->{model} );
    my $effort      = h( $config->{effort} );
    return page( "The Prompt Behind the Perl5 PR Reviews", <<~"END" );
    <p class="sub"><a href="index.html">&larr; all reports</a></p>
    <h1>The Prompt Behind the Reviews</h1>
    <p>Every pull request is reviewed twice from this prompt, and then the two reviews are merged.
    <a href="$code/commits/main/prompt.md">Its history</a> is on GitHub.</p>
    <div class="prompt-layout">
    <div class="prompt-text">
    $prompt
    </div>
    <aside class="prompt-side">
    <h2>How a review runs</h2>
    <p>Claude Code starts in a directory with the pull request's files: <code>pr.md</code>, with its
    number, title, author, size, commits, description and discussion, <code>pr.diff</code>, its full
    diff, for pull requests with several commits <code>commits.diff</code>, each commit's own diff, and
    for pull requests that refer to issues <code>issues.md</code>, with up to
    $config->{max_linked_issues} of them, their reports and their discussions, those it fixes first.
    In the prompt, <code>{{blead_sha}}</code> and <code>{{checkout_dir}}</code> are replaced by the
    blead commit and the path of a read-only checkout of blead with its full history. The command is:</p>
    <pre><code>timeout $config->{review_timeout} claude -p "&lt;the prompt&gt;" --model $model --effort $effort --output-format json --settings claude-settings.json --mcp-config claude-mcp.json --strict-mcp-config --json-schema "&lt;the schema&gt;"</code></pre>
    <p>The schema describes the JSON that the prompt asks for, so that Claude Code returns the answer in
    that shape. The answer is rendered with all HTML removed.</p>
    <h2>What Claude Code may do</h2>
    <p>These settings let it read these files and the blead checkout, and run read-only git commands on
    the checkout through <a href="$code/blob/main/lib/Perl5Scanner/Review/GitTool.pm">a tool</a> that
    allows only listed subcommands and options. It can't run other commands, write files or reach the
    network.</p>
    <pre><code>$settings</code></pre>
    </aside>
    </div>
    <h2>The Merge</h2>
    <p>Two reviews of the same pull request find partly different problems. So Claude Code reviews each one
    a second time, in a directory of its own, where it can't see the first review. It then runs a third
    time with this prompt, the same settings and a schema that fits the prompt, checks the findings of both
    reviews and merges them into one review. <code>{{reports}}</code> is replaced by both lists of
    findings, labelled A1, A2, B1 and so on. The pages show the merged review without the findings that
    were refuted or ask for nothing. Older reports, up to 2026-12-20, come from a single review, without
    its findings of severity <code>low</code> that asked for nothing.
    The merge is inspired by <a href="https://github.com/Ovid/paad">PAAD</a> by Ovid, whose
    <code>/agentic-review</code> also has several reviewers and then checks their findings against the code.
    <a href="$code/commits/main/merge-prompt.md">Its history</a> is on GitHub.</p>
    <div class="prompt-text">
    $merge
    </div>
    <h2>The Consolidation</h2>
    <p>Each push is reviewed from scratch, so a problem that the report of the previous push named can be
    missing from the new one although the push didn't fix it. So after a push to a reviewed pull request,
    Claude Code runs again with this prompt, in a directory that also holds the previous push's diff as
    <code>previous.diff</code>. It checks each finding of the previous report against the new code. The
    findings that are still there and that the new review doesn't name are added to the new report.
    <code>{{reports}}</code> is replaced by the new findings, labelled N1, N2 and so on, and the previous
    ones, labelled P1, P2 and so on, and <code>{{previous_sha}}</code> by the previous push's commit.
    <a href="$code/commits/main/consolidate-prompt.md">Its history</a> is on GitHub.</p>
    <div class="prompt-text">
    $consolidate
    </div>
    <h2>The Impact Rating</h2>
    <p>Next, Claude Code runs again, with the same settings but this prompt, and rates how much Perl
    users would care about the pull request.
    <a href="$code/commits/main/impact-prompt.md">Its history</a> is on GitHub.</p>
    <div class="prompt-text">
    $impact
    </div>
    <h2>The Platform Tags</h2>
    <p>Last, Claude Code runs once more, with the same settings but this prompt, and tags the platforms
    that the change is limited to and those it might break. Which platforms perl5's CI builds on doesn't
    come from Claude: it is fixed in the code that renders the pages.
    <a href="$code/commits/main/platform-prompt.md">Its history</a> is on GitHub.</p>
    <div class="prompt-text">
    $platforms
    </div>
    END
}

my %column_labels = (
    stopper     => "Stop",
    code        => "Code",
    test        => "Test",
    doc         => "Doc",
    comment     => "Cmt",
    contributor => "Ctrb",
);

sub column_head ($category) {
    return qq(<th class="cat" data-numeric="1" title="$categories{$category}">)
      . qq(<span class="tag $category">$column_labels{$category}</span></th>);
}

my $newer_push_badge = qq( <span class="state newer")
  . qq( title="a newer push isn't reviewed yet, so the review may be outdated">new push</span>);

sub table_row ($report) {
    my $counts = $report->{revisions}[0]{counts};
    my $state  = h( $report->{state} );
    my $author = h( $report->{author} // "" );
    my $cells  = join "", map count_cell( $_, $counts->{$_} ), @category_order;
    my $found  = join( " ", grep $counts->{$_}, @category_order ) || "none";
    my $number = $report->{number};
    return
        qq(<tr data-author="$author" data-state="$state" data-cats="$found")
      . qq( data-platforms="${\ platforms_attribute( $report->{revisions}[0]{platforms} ) }">)
      . qq(<td class="n github" data-sort="$number">)
      . qq(<a href="${\ h( $report->{url} ) }">#$number&nbsp;&#8599;</a></td>)
      . qq(<td class="report"><a href="pr/$number.html">${\ h( $report->{title} ) }</a>)
      . ( has_unreviewed_push($report) ? $newer_push_badge : "" ) . "</td>"
      . qq(<td class="who">${\ author_html($report) }</td>)
      . qq(<td class="opened" data-sort="${\ h( $report->{created_at} // "" ) }">${\ opened($report) }</td>)
      . qq(<td class="st">${\ state_badge($report) }</td>)
      . score_cell( merge_score($report) )
      . impact_cell( $report->{revisions}[0]{impact} )
      . platform_cell( $report->{revisions}[0]{platforms} )
      . qq($cells</tr>\n);
}

# Sorts pull requests for all platforms after the specific ones, and untagged
# ones last.
sub platform_cell ($tags) {
    return qq(<td class="plat-cell zero" data-sort="zzzz">&middot;</td>) if not $tags->{platforms};
    my @specific = grep $_ ne "all", $tags->{platforms}->@*;
    my $sort     = @specific ? join " ", map $platform_labels{$_}, @specific : "zzz";
    my $title    = h( tooltip_lines( $tags->{reason} . ci_note($tags) ) ) =~ s/\n/&#10;/gr;
    return
      qq(<td class="plat-cell" data-sort="${\ h($sort) }" title="$title">)
      . platform_chips($tags) . "</td>";
}

sub score_cell ($score) {
    return qq(<td class="n zero score" data-sort="999999">&middot;</td>) if not defined $score;
    my $badness = ( log( max( 16, $score ) ) / log(2) - 4 ) / 5;
    my $class   = $score < 32 ? "n score tinted close" : "n score tinted";
    return qq(<td class="$class" data-sort="$score")    #
      . share_style( badness => $badness ) . qq(>$score</td>);
}

sub share_style (%shares) {
    my @properties = map sprintf( "--%s: %d%%", $_, 100 * min( 1, max( 0, $shares{$_} ) ) ),
      sort keys %shares;
    return qq{ style="${\ join "; ", @properties }"};
}

sub impact_cell ($impact) {
    my $value = $impact->{impact};
    return qq(<td class="n zero" data-sort="-1">&middot;</td>) if not defined $value;
    my $class = $value >= 7 ? "n faded big-impact" : "n faded";
    my $title = "$value/10: ${\ impact_band($value) }&#10;&#10;"
      . ( h( tooltip_lines( $impact->{reason} ) ) =~ s/\n/&#10;/gr );
    return qq(<td class="$class" data-sort="$value" title="$title")    #
      . share_style( strength => ( $value / 8 )**2, ink => $value / 5 )
      . qq(>$value<span class="of">/10</span></td>);
}

sub impact_band ($value) {
    my ($band) = grep $value <= ( $_->[0] =~ /(\d+)\z/ )[0], @impact_scale;
    return $band->[1];
}

sub tooltip_lines ($text) {
    local $Text::Wrap::columns = 50;
    return Text::Wrap::wrap( "", "", $text // "" );
}

sub display_time ($iso)    #
{ qq(<time datetime="$iso">) . ( $iso =~ s/\A(\S{10})T(\d\d:\d\d).*/$1 $2 UTC/r ) . "</time>" }

sub opened ($report) { $report->{created_at} ? display_time( $report->{created_at} ) : "" }

sub count_cell ( $category, $count ) {
    return qq(<td class="n zero" data-sort="0">&middot;</td>) if not $count;
    my $class = $category eq "stopper" ? "n stop" : "n";
    return
      qq(<td class="$class" data-sort="$count"><span class="count $category">$count</span></td>);
}

my $feed_size = 50;

# Writes an empty feed for authors without finished reviews too, because their
# cards link to it.
sub write_feeds ( $config, $out, @reports ) {
    my @entries = sort { $b->{updated} cmp $a->{updated} } feed_entries( $config, @reports );
    $out->child("reviews.atom")->spew_raw( feed_xml( $config, undef, @entries ) );
    $out->child("authors")->mkpath;
    my %seen;
    for my $login ( grep !$seen{$_}++, grep defined, map $_->{author}, @reports ) {
        my @own = grep $_->{author} eq $login, @entries;
        $out->child( authors => "$login.atom" )->spew_raw( feed_xml( $config, $login, @own ) );
    }
    return;
}

# A review counts as finished once no step that changes its findings is still
# to come: the second review, the merge and the consolidation. Steps that failed
# for good don't hold it back, because they no longer count as pending.
sub feed_entries ( $config, @reports ) {
    my %unfinished = map +( "$_->{dir}" => 1 ), pending_second_reviews($config),
      pending_merges($config), pending_consolidations($config);
    return map report_entries( $config, $_, \%unfinished ), @reports;
}

sub report_entries ( $config, $report, $unfinished ) {
    my $first = $report->{revisions}[-1];
    return map feed_entry( $config, $report, $_, $_ != $first ),
      grep +( $_->{status} eq "reviewed" and $_->{finished_at} and not $unfinished->{ $_->{dir} } ),
      $report->{revisions}->@*;
}

# Leaves out the merge conflict finding that the render adds, because GitHub's
# conflict state comes and goes without a new review, and would change an entry
# without changing its time.
sub feed_entry ( $config, $report, $revision, $after_push ) {
    my ( $number, $sha ) = ( $report->{number}, $revision->{sha} );
    my @findings   = grep !$_->{from_github}, $revision->{review}{findings}->@*;
    my $counts     = count_findings( { findings => \@findings } );
    my $report_url = "$config->{base_url}/pr/$number.html";
    my $verdict    = $revision->{review}{verdict} // "";
    my $content    = join "\n", "<p>${\ findings_count_html($counts) }</p>",
      ( length $verdict ? "<p>${\ inline_html($verdict) }</p>" : () ),
      qq(<p><a href="${\ h($report_url) }">Report page</a> &middot; commit)
      . " ${\ commit_link( $report, $sha ) } &middot; "
      . ( $after_push ? "review after a push" : "first review" ) . "</p>";
    return {
        author  => $report->{author},
        updated => $revision->{finished_at},
        fields  => [
            title => feed_text(
                "#$number " . ( $report->{title} // "" ) . " (${\ findings_count($counts) })"
            ),
            link      => $report_url,
            id        => feed_id( $config, "pr/$number/$sha" ),
            published => $revision->{reviewed_at},
            updated   => $revision->{finished_at},
            content   => { type => "html", content => $content },
        ],
    };
}

sub findings_count ($counts) { join( ", ", count_labels($counts) ) || "no findings" }

sub findings_count_html ($counts) {
    my @labels = count_labels($counts);
    return "No issues found." if not @labels;

    $labels[0] = "<strong>$labels[0]</strong>" if $counts->{stopper};
    return join ", ", @labels;
}

# Lists the show stoppers first, because @category_order starts with them.
sub count_labels ($counts)    #
{ map count_label( $_, $counts->{$_} ), grep $counts->{$_}, @category_order }

sub count_label ( $category, $count ) {
    my $label = $categories{$category};
    $label .= "s" if $category eq "stopper" and $count > 1;
    return "$count $label";
}

sub feed_xml ( $config, $login, @entries ) {
    my $title = "LLM Reviews of Perl5 Pull Requests" . ( $login ? " by \@$login" : "" );
    my $file  = $login ? author_feed_path($login) : "reviews.atom";
    my $feed  = XML::Atom::SimpleFeed->new(
        title   => feed_text($title),
        link    => "$config->{base_url}/",
        link    => { rel => "self", href => "$config->{base_url}/$file" },
        id      => feed_id( $config, $login ? "authors/${\ uri_escape($login) }" : "reviews" ),
        updated => @entries ? $entries[0]{updated} : now_iso(),
        author  => { name => "perl5scanner", uri => $config->{code_url} },
    );
    $feed->add_entry( fresh_copy( $_->{fields}->@* ) )
      for grep defined, @entries[ 0 .. $feed_size - 1 ];
    return $feed->as_string;
}

# Gives XML::Atom::SimpleFeed copies of an entry's fields, because it escapes
# the strings it gets in place, and its encoding step then empties them, so an
# entry would come out blank in the second feed that has it.
sub fresh_copy (@fields) { map +( ref ? +{ $_->%* } : $_ ), @fields }

# Marks plain text as such, because XML::Atom::SimpleFeed takes a string as HTML.
sub feed_text ($text) { +{ type => "text", content => $text } }

sub author_feed_path ($login) { "authors/${\ uri_escape($login) }.atom" }

# Makes tag URIs (RFC 4151) with the site's host, because Atom ids must never
# change, and the URLs of the pages could.
sub feed_id ( $config, $name ) {
    my ($host) = $config->{base_url} =~ m{\A\w+://([^/:]+)};
    return "tag:$host,2026-12-22:$name";
}

1;
