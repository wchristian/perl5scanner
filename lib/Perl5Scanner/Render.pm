package Perl5Scanner::Render;
use strictures 2;
use experimental qw( signatures postderef );

use Exporter 'import';
use CommonMark;
use Digest::SHA 'sha256_base64';
use HTML::Entities 'encode_entities';
use Path::Tiny 'path';
use Perl5Scanner::Files qw( read_json write_json now_iso );

our @EXPORT_OK = qw( markdown_html count_findings collect_reports render_all );

=head1 NAME

Perl5Scanner::Render - turn reviews into the public report pages and the index

=head1 SYNOPSIS

    my @reports = render_all($config);

Writes C<pr/E<lt>numberE<gt>.html> for every pull request with a review, holding
all its reviewed revisions newest first, plus C<index.html> and C<index.json>
listing them all, into the output directory. Review text is LLM output, so it is
rendered by CommonMark, which drops raw HTML and unsafe links, and every page
carries a Content-Security-Policy that allows no script, except the index's own
sorting script, which is allowed by its hash.

=cut

sub markdown_html ($markdown) { CommonMark->markdown_to_html($markdown) }

sub h ($text) { encode_entities( $text // "", q(<>&"') ) }

=head2 count_findings

    my $counts = count_findings($markdown);    # { show_stoppers => 1, other => 4 }

Counts the top-level list items under the review's second-level headings. Items
under a heading containing "show stopper" count as show stoppers, those under
"Summary" and "Notes for the contributor" count as neither, the rest as other
findings.

=cut

sub count_findings ($markdown) {
    my %counts = ( show_stoppers => 0, other => 0 );
    my $section;
    for my $line ( split /\n/, $markdown ) {
        if ( $line =~ /\A##\s+(.*)/ ) { $section = section_kind($1); next }
        $counts{$section}++ if $section and $line =~ /\A[-*]\s+\S/;
    }
    return \%counts;
}

sub section_kind ($heading) {
    return "show_stoppers" if $heading =~ /show\s*-?\s*stopper/i;
    return undef           if $heading =~ /\Asummary|notes for the contributor/i;
    return "other";
}

=head2 collect_reports

Returns one hashref per pull request with a review: its C<prs.json> data plus
C<revisions>, newest first, each with sha, status, timestamps, cost, Markdown and
counts.

=cut

sub collect_reports ($config) {
    my $state_dir = path( $config->{state_dir} );
    my $reviews   = $state_dir->child("reviews");
    return if not $reviews->exists;
    my $prs = read_json( $state_dir->child("prs.json"), {} );
    my @reports;
    for my $pr_dir ( grep -d, $reviews->children ) {
        my @revisions = sort { $b->{reviewed_at} cmp $a->{reviewed_at} }
          map revision( $_, $state_dir ), grep $_->child("review.md")->exists, $pr_dir->children;
        next if not @revisions;
        my $number = $pr_dir->basename;
        push @reports,
          {
            ( $prs->{$number} // fallback_summary( $state_dir, $number, $revisions[0] ) )->%*,
            number    => 0 + $number,
            revisions => \@revisions
          };
    }
    return sort { $b->{revisions}[0]{reviewed_at} cmp $a->{revisions}[0]{reviewed_at} } @reports;
}

sub revision ( $dir, $state_dir ) {
    my $meta     = read_json( $dir->child("meta.json"), {} );
    my $markdown = $dir->child("review.md")->slurp_utf8;
    return {
        sha         => $dir->basename,
        status      => $meta->{status}      // "reviewed",
        reviewed_at => $meta->{reviewed_at} // "",
        model       => $meta->{model}       // "",
        cost_usd    => $meta->{cost_usd},
        markdown    => $markdown,
        counts      => count_findings($markdown),
    };
}

sub fallback_summary ( $state_dir, $number, $revision ) {
    my $pull = read_json( $state_dir->child( queue => $number, $revision->{sha}, "pr.json" ), {} );
    return { $pull->%{qw( title author url )}, state => "unknown" };
}

sub render_all ($config) {
    my $out     = path( $config->{out_dir} );
    my @reports = collect_reports($config);
    $out->child( pr => "$_->{number}.html" )->touchpath->spew_utf8( report_page( $config, $_ ) )
      for @reports;
    $out->child("index.html")->spew_utf8( index_page( $config, @reports ) );
    write_json( $out->child("index.json"), [ map index_row($_), @reports ] );
    return @reports;
}

sub index_row ($report) {
    my $latest = $report->{revisions}[0];
    return {
        $report->%{qw( number title author url state )},
        revisions     => scalar $report->{revisions}->@*,
        reviewed_at   => $latest->{reviewed_at},
        head_sha      => $latest->{sha},
        status        => $latest->{status},
        show_stoppers => $latest->{counts}{show_stoppers},
        other         => $latest->{counts}{other},
        report        => "pr/$report->{number}.html",
    };
}

my $style = <<~'END';
    body { font-family: system-ui, sans-serif; max-width: 60rem; margin: 2rem auto; padding: 0 1rem; line-height: 1.5; color: #222; }
    .banner { background: #fff6d8; border: 1px solid #e6cf7a; padding: .75rem 1rem; border-radius: 4px; }
    table { border-collapse: collapse; width: 100%; }
    th, td { text-align: left; padding: .3rem .5rem; border-bottom: 1px solid #ddd; vertical-align: top; }
    th { cursor: pointer; user-select: none; }
    td.num { text-align: right; }
    .stop { color: #b00020; font-weight: bold; }
    pre { background: #f4f4f4; padding: .5rem; overflow-x: auto; }
    code { background: #f4f4f4; }
    section.revision { border-top: 2px solid #ccc; margin-top: 2rem; }
    .meta { color: #666; font-size: .9em; }
    END

sub page ( $title, $body, %args ) {
    my $script = $args{script} ? "<script>$args{script}</script>" : "";
    my $csp    = "default-src 'none'; style-src 'unsafe-inline'"
      . ( $args{script} ? "; script-src 'sha256-" . sha256_base64( $args{script} ) . "='" : "" );
    return <<~"END";
    <!DOCTYPE html>
    <html lang="en">
    <head>
    <meta charset="utf-8">
    <meta http-equiv="Content-Security-Policy" content="$csp">
    <meta name="robots" content="noindex">
    <title>${\ h($title) }</title>
    <style>$style</style>
    </head>
    <body>
    $body$script
    </body>
    </html>
    END
}

sub banner ($config) {
    my $code = h( $config->{code_url} );
    return <<~"END";
    <p class="banner">These reports are written by an LLM (Claude Code) from each pull request's
    first post, commit messages and diff, and nothing else. They may be wrong, and nothing in them
    is a requirement of the Perl project: use them or ignore them as you see fit. No LLM posts
    anything on GitHub; the link there comes from a plain script. Source: <a href="$code">$code</a></p>
    END
}

sub report_page ( $config, $report ) {
    my $number   = $report->{number};
    my $sections = join "",   map revision_section($_), $report->{revisions}->@*;
    my $older    = join ", ", map qq(<a href="#$_->{sha}">${\ substr $_->{sha}, 0, 10 }</a>),
      $report->{revisions}->@*;
    my $title = "#$number: " . ( $report->{title} // "" );
    return page( "perl5 PR $title", <<~"END" );
    <p><a href="../index.html">All reports</a></p>
    <h1>${\ h($title) }</h1>
    ${\ banner($config) }
    <p class="meta">By ${\ h( $report->{author} ) }, state: ${\ h( $report->{state} ) },
    <a href="${\ h( $report->{url} ) }">pull request on GitHub</a>.
    Reviewed revisions, newest first: $older</p>
    $sections
    END
}

sub revision_section ($revision) {
    my $cost =
      defined $revision->{cost_usd} ? sprintf( ", cost \$%.2f", $revision->{cost_usd} ) : "";
    return <<~"END";
    <section class="revision" id="$revision->{sha}">
    <p class="meta">Revision $revision->{sha}, reviewed $revision->{reviewed_at}
    with ${\ h( $revision->{model} ) }$cost</p>
    ${\ markdown_html( $revision->{markdown} ) }
    </section>
    END
}

my $index_script = <<~'END';
    const table = document.querySelector("table"), body = table.tBodies[0];
    const open_only = document.querySelector("#open-only");
    open_only.addEventListener("change", () => {
        for (const row of body.rows) row.hidden = open_only.checked && row.dataset.state !== "open";
    });
    table.tHead.addEventListener("click", event => {
        const column = event.target.cellIndex, numeric = event.target.dataset.numeric;
        if (column === undefined) return;
        const direction = event.target.dataset.direction = event.target.dataset.direction === "asc" ? "desc" : "asc";
        const key = row => row.cells[column].dataset.sort ?? row.cells[column].textContent;
        const rows = [...body.rows].sort((a, b) => numeric ? key(a) - key(b) : key(a).localeCompare(key(b)));
        if (direction === "desc") rows.reverse();
        body.append(...rows);
    });
    END

sub index_page ( $config, @reports ) {
    my $rows = join "", map index_html_row( index_row($_) ), @reports;
    return page( "perl5 pull request reviews", <<~"END", script => $index_script );
    <h1>LLM reviews of perl5 pull requests</h1>
    ${\ banner($config) }
    <p>${\ scalar @reports } reports, updated ${\ now_iso() }.
    <label><input type="checkbox" id="open-only"> open pull requests only</label>
    Click a column heading to sort. Also as <a href="index.json">JSON</a>.</p>
    <table>
    <thead><tr><th data-numeric="1">PR</th><th>Title</th><th>Author</th><th>State</th>
    <th data-numeric="1">Show stoppers</th><th data-numeric="1">Other findings</th>
    <th data-numeric="1">Revisions</th><th>Latest review</th></tr></thead>
    <tbody>
    $rows</tbody>
    </table>
    END
}

sub index_html_row ($row) {
    my ( $state, $url, $title, $author ) = map h($_), $row->@{qw( state url title author )};
    my $stop = $row->{show_stoppers} ? " stop" : "";
    return
        qq(<tr data-state="$state"><td class="num" data-sort="$row->{number}">)
      . qq(<a href="$url">#$row->{number}</a></td><td><a href="$row->{report}">$title</a></td>)
      . qq(<td>$author</td><td>$state</td><td class="num$stop">$row->{show_stoppers}</td>)
      . qq(<td class="num">$row->{other}</td><td class="num">$row->{revisions}</td>)
      . qq(<td>$row->{reviewed_at}</td></tr>\n);
}

1;
