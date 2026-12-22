use Test2::V0;
use strictures 2;
use experimental qw( signatures postderef );

use FindBin;
use lib "$FindBin::Bin/../lib";
use Path::Tiny 'tempdir';
use Perl5Scanner::Files qw( load_config read_json write_json );
use Perl5Scanner::Pipeline qw( pipeline_status write_pipeline_status );

my $root = tempdir;
my ( $state, $out ) = map $root->child($_), qw( state out );
$_->mkpath for $state, $out;
my $config_file = $root->child("config.json");
write_json( $config_file,
    { state_dir => "$state", out_dir => "$out", max_reviews_per_day => 3, schedule_minutes => 15 }
);
my $config = load_config($config_file);

sub queue ( $number, $sha, $title ) {
    write_json( $state->child( queue => $number, $sha, "pr.json" ),
        { number => $number, title => $title } );
}

sub review_meta ( $number, $sha, %meta ) {
    my $dir = $state->child( reviews => $number, $sha );
    $dir->mkpath;
    write_json( $dir->child("meta.json"), \%meta );
    $dir->child("review.json")->spew_raw("{}") if ( $meta{status} // "" ) eq "reviewed";
}

subtest "an idle pipeline with no history" => sub {
    my $status = pipeline_status($config);
    is $status->{run}, { state => "unknown" };
    is $status->{github_check},           undef;
    is $status->{reviews_running},        [];
    is $status->{waiting},                0;
    is $status->{typical_review_seconds}, undef;
    is $status->{last_review},            undef;
    is $status->{schedule_minutes},       15;
    ok $status->{disk_space}{free_bytes} > 0, "the free disk space";
    is [ $status->@{qw( review_limit reviews_left next_review_slot_at )} ], [ 3, 3, undef ],
      "the review limit, all of it free";
};

queue( 1, "aaa", "Old one" );
queue( 2, "bbb", "Running one" );
queue( 3, "ccc", "Waiting one" );
queue( 4, "ddd", "Another waiting one" );
review_meta(
    1, "aaa",
    status          => "reviewed",
    last_attempt_at => "2026-12-10T10:00:00Z",
    reviewed_at     => "2026-12-10T10:04:00Z",
);
review_meta(
    9, "zzz",
    status          => "reviewed",
    last_attempt_at => "2026-12-10T11:00:00Z",
    reviewed_at     => "2026-12-10T11:02:00Z",
);
review_meta(
    8, "yyy",
    status          => "reviewed",
    last_attempt_at => "2026-12-10T12:00:00Z",
    reviewed_at     => "2026-12-10T12:10:00Z",
);
review_meta(
    2, "bbb",
    status          => "running",
    last_attempt_at => "2026-12-10T13:00:00Z",
    attempts        => 1,
);
write_json( $state->child("fetch.json"), { at => "2026-12-10T12:59:00Z", ok => 1, queued => 2 } );

subtest "a run in its review step" => sub {
    write_json( $state->child("pipeline-phase.json"),
        { state => "running", phase => "review", run_started_at => "2026-12-10T12:59:00Z" } );
    my $status = pipeline_status($config);
    is $status->{typical_review_seconds}, 240, "the median of the finished reviews' durations";
    is $status->{reviews_running},
      [
        {
            kind       => "review",
            number     => 2,
            sha        => "bbb",
            title      => "Running one",
            started_at => "2026-12-10T13:00:00Z",
            eta        => "2026-12-10T13:04:00Z",
        },
      ];
    is $status->{waiting}, 2, "queued revisions not being reviewed";
    is $status->{last_review}, { number => 8, reviewed_at => "2026-12-10T12:10:00Z" },
      "the newest finished review";
    is $status->{github_check}{queued}, 2;
    is $status->{unrated},              3, "reviewed revisions without an impact rating";
    is $status->{untagged},             3, "or without platform tags";
    is $status->{reviewed_once},        0, "older reviews get no second one";
    is $status->{unmerged},             0, "and no merge";
    is $status->{unconsolidated},       0, "or consolidation";
};

subtest "a running second review" => sub {
    my $dir = $state->child(qw( reviews 9 zzz ));
    write_json( $dir->child("meta.json"), { status => "reviewed", review_twice => 1 } );
    is pipeline_status($config)->{reviewed_once}, 1;
    write_json( $dir->child("second.json"),
        { status => "running", last_attempt_at => "2026-12-10T13:01:00Z", attempts => 1 } );
    my $status = pipeline_status($config);
    is [ $status->{reviews_running}[1]->@{qw( kind number eta )} ], [ "second", 9, undef ];
    is $status->{waiting},       2, "doesn't count as a waiting review";
    is $status->{reviewed_once}, 0, "and no longer as one to review again";
};

subtest "a running merge" => sub {
    my $dir = $state->child(qw( reviews 9 zzz ));
    write_json( $dir->child("second.json"), { status => "reviewed", attempts => 1 } );
    is pipeline_status($config)->{unmerged}, 1;
    write_json( $dir->child("merge.json"),
        { status => "running", last_attempt_at => "2026-12-10T13:02:00Z", attempts => 1 } );
    my $status = pipeline_status($config);
    is [ $status->{reviews_running}[1]->@{qw( kind number eta )} ], [ "merge", 9, undef ];
    is $status->{unmerged}, 0, "doesn't count as one to merge";
    $dir->child("merge.json")->remove;
    $dir->child("second.json")->remove;
};

subtest "a running consolidation" => sub {
    my $record = $state->child(qw( reviews 9 zzz consolidate.json ));
    write_json( $record,
        { status => "running", last_attempt_at => "2026-12-10T13:03:00Z", attempts => 1 } );
    is [ pipeline_status($config)->{reviews_running}[1]->@{qw( kind number eta )} ],
      [ "consolidate", 9, undef ];
    $record->remove;
};

subtest "a running impact rating" => sub {
    write_json( $state->child(qw( reviews 9 zzz impact.json )),
        { status => "running", last_attempt_at => "2026-12-10T13:01:00Z", attempts => 1 } );
    my $status = pipeline_status($config);
    is $status->{reviews_running}[1],
      {
        kind       => "impact",
        number     => 9,
        sha        => "zzz",
        title      => undef,
        started_at => "2026-12-10T13:01:00Z",
        eta        => undef
      };
    is $status->{waiting}, 2, "doesn't count as a waiting review";
    is $status->{unrated}, 2, "and no longer as one to rate";
    $state->child(qw( reviews 9 zzz impact.json ))->remove;
};

subtest "a running platform tagging" => sub {
    write_json( $state->child(qw( reviews 9 zzz platforms.json )),
        { status => "running", last_attempt_at => "2026-12-10T13:01:00Z", attempts => 1 } );
    my $status = pipeline_status($config);
    is [ $status->{reviews_running}[1]->@{qw( kind number eta )} ], [ "platforms", 9, undef ];
    is $status->{untagged}, 2, "doesn't count as one to tag";
    $state->child(qw( reviews 9 zzz platforms.json ))->remove;
};

subtest "a running last attempt leaves the number of other waiting ones as it is" => sub {
    my $meta_file = $state->child(qw( reviews 2 bbb meta.json ));
    my $meta      = read_json($meta_file);
    write_json( $meta_file, { $meta->%*, attempts => 2 } );
    write_json( $state->child(qw( reviews 9 zzz impact.json )),
        { status => "running", last_attempt_at => "2026-12-10T13:01:00Z", attempts => 2 } );
    my $status = pipeline_status($config);
    is $status->{waiting}, 2;
    is $status->{unrated}, 2;
    write_json( $meta_file, $meta );
    $state->child(qw( reviews 9 zzz impact.json ))->remove;
};

subtest "a stale running marker outside the review step is not shown" => sub {
    write_json( $state->child("pipeline-phase.json"),
        { state => "idle", result => "failed", run_started_at => "2026-12-10T12:59:00Z" } );
    my $status = pipeline_status($config);
    is $status->{reviews_running}, [];
    is $status->{run}{result},     "failed";
};

subtest "write_pipeline_status publishes pipeline.json" => sub {
    write_pipeline_status($config);
    is read_json( $out->child("pipeline.json") )->{waiting}, 3;
    is scalar read_json( $state->child("disk-space.json") )->@*, 1,
      "and records the free disk space";
};

done_testing;
