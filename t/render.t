use Test2::V0;
use strictures 2;
use experimental qw( signatures postderef );

use FindBin;
use lib "$FindBin::Bin/lib", "$FindBin::Bin/../lib";
use Digest::SHA 'sha256_base64';
use Path::Tiny 'tempdir';
use Perl5Scanner::Files qw( load_config read_json write_json );
use Perl5Scanner::Render qw( markdown_html count_findings render_all );

subtest "Markdown rendering drops raw HTML and unsafe links" => sub {
    is markdown_html("<script>alert(1)</script>\n"), "<!-- raw HTML omitted -->\n";
    unlike markdown_html("a <img src=x onerror=alert(1)> b\n"), qr/<img/;
    unlike markdown_html("[x](javascript:alert(1))\n"),         qr/javascript:/;
    like markdown_html("`<b>`\n"),                              qr/&lt;b&gt;/;
};

my $review = <<~'END';
    ## Summary
    Adds a thing.
    ## Show stoppers
    - It breaks the build.
    ## Code issues
    - One.
      - A sub-point that is not counted.
    - Two.
    ## Test issues
    None.
    ## Notes for the contributor
    - Add yourself to AUTHORS.
    END

subtest "findings are counted per kind of section" => sub {
    is count_findings($review), { show_stoppers => 1, other => 2 };
    is count_findings("## Show stoppers\nNone.\n## Code issues\nNone.\n"),
      { show_stoppers => 0, other => 0 };
};

sub add_review ( $dir, $number, $sha, $reviewed_at, $markdown ) {
    my $review_dir = $dir->child( reviews => $number, $sha );
    $review_dir->mkpath;
    $review_dir->child("review.md")->spew_utf8($markdown);
    write_json( $review_dir->child("meta.json"),
        { status => "reviewed", reviewed_at => $reviewed_at, model => "opus", cost_usd => 0.5 } );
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
                state  => "open"
            },
        }
    );
    add_review( $dir, 1, "aaa", "2026-12-01T00:00:00Z", $review );
    add_review( $dir, 2, "bbb", "2026-12-02T00:00:00Z", "## Code issues\n- First pass.\n" );
    add_review( $dir, 2, "ccc", "2026-12-03T00:00:00Z",
        "## Code issues\nNone.\n<script>evil()</script>\n" );
    my $config_file = $dir->child("config.json");
    write_json( $config_file, { state_dir => "$dir", out_dir => "$out" } );
    render_all( load_config($config_file) );

    my $index = read_json( $out->child("index.json") );
    is [ map $_->{number}, $index->@* ], [ 2, 1 ], "newest review first";
    is [ $index->[0]->@{qw( revisions head_sha other )} ], [ 2, "ccc", 0 ],
      "latest revision counts";
    is [ $index->[1]->@{qw( show_stoppers state )} ], [ 1, "merged" ];

    my $page = $out->child(qw( pr 2.html ))->slurp_utf8;
    unlike $page, qr/<script>evil/, "LLM output can't add scripts";
    like $page, qr/content="default-src 'none'; style-src 'unsafe-inline'"/,
      "report pages allow no script";
    ok index( $page, 'id="ccc"' ) < index( $page, 'id="bbb"' ), "newest revision first";

    my $index_html = $out->child("index.html")->slurp_utf8;
    like $index_html, qr/Old &lt;b&gt;one&lt;\/b&gt;/, "titles are escaped";
    my ($script) = $index_html =~ m{<script>(.*?)</script>}s;
    like $index_html, qr/script-src 'sha256-\Q${\ sha256_base64($script) }\E='/,
      "the index script is allowed by its hash";
};

done_testing;
