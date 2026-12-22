package Perl5Scanner::Fetch;
use strictures 2;
use experimental qw( signatures postderef );

use Exporter 'import';
use Feature::Compat::Try;
use List::Util 'uniq';
use Path::Tiny 'path';
use Perl5Scanner::Fetch::FilteredDiff qw( filtered_diff commit_diffs );
use Perl5Scanner::Files qw( read_json write_json now_iso );
use Perl5Scanner::Review 'pending_reviews';

our @EXPORT_OK = qw( fetch_pulls issue_references );

=head1 NAME

Perl5Scanner::Fetch - queue pull requests for review

=head1 SYNOPSIS

    my @queued = fetch_pulls( github => $github, config => $config );

Queues the head commits of open pull requests, drafts included, that were never
queued before. So a push queues a pull request again, but new comments don't.
New pull requests are queued newest first, until C<max_new_per_run> are waiting
for review. A push to a pull request that already has a review is always
queued, because it is reviewed before new pull requests (see
L<Perl5Scanner::Review/pending_reviews>). When
the new head's diff is the same as that of the last reviewed head, apart from
C<index> lines and hunk headers, as after a rebase, C<same_diff_as> in its
C<pr.json> names that head, and the new one isn't reviewed.

A queue entry is C<queue/E<lt>numberE<gt>/E<lt>head shaE<gt>/pr.json> and
C<pr.diff> under the state directory. C<pr.json> holds the pull request's
metadata, diff size, commits and its whole discussion: conversation comments,
comments on diff lines and reviews. Diffs larger than C<max_diff_bytes>, or too
large for GitHub to send, are made from git instead, without the files listed in
C<omitted_files> (see L<Perl5Scanner::Fetch::FilteredDiff>). If that is still
too large, or git fails, no diff is saved, and C<pr.json> marks it as too large.
For a pull request with more than one commit, C<commits.diff> holds each
commit's own diff from git, unless it is larger than C<max_diff_bytes> or git
fails.

C<issues> in C<pr.json> holds up to C<max_linked_issues> issues with their
discussion: first those that the pull request fixes, as GitHub links them or as
its description or commit messages say, then those they mention (see
L</issue_references>). C<relation> in each tells which of the two it is.

Also keeps C<prs.json> up to date: title, author and state of every pull request
that is open or has been queued, so that the index can show which ones were
merged or closed since, and for open ones GitHub's C<mergeable> state and review
decision, so that it can mark merge conflicts and approvals, and the head commit
with the time a fetch first saw it, so that it can say when a review is
outdated. Caches authors'
display names in C<users.json>.

Returns the queued entries' C<pr.json> data.

=cut

sub fetch_pulls (%args) {
    my ( $github, $config ) = @args{qw( github config )};
    my $state_dir = path( $config->{state_dir} );
    my $prs_file  = $state_dir->child("prs.json");
    my $prs       = read_json( $prs_file,                       {} );
    my $users     = read_json( $state_dir->child("users.json"), {} );

    my @open   = sort { $b->{number} <=> $a->{number} } $github->open_pulls;
    my %states = $github->open_pull_states;
    $prs->{ $_->{number} } = open_pull_summary( $_, $users, $prs, $states{ $_->{number} } )
      for @open;
    refresh_closed( $github, $prs, $users, { map +( $_->{number} => 1 ), @open } );

    my $room = $config->{max_new_per_run} - pending_reviews($config);
    my @queued;
    for my $pull (@open) {
        my $dir = $state_dir->child( queue => $pull->{number}, $pull->{head}{sha} );
        next if $dir->exists;
        my $is_push = last_reviewed_head( $state_dir->child( reviews => $pull->{number} ) );
        next if $room <= 0 and not $is_push;
        push @queued, queue_pull( $github, $config, $users, $pull, $dir );
        $room-- if not $is_push;
        $prs->{ $pull->{number} }{author_name} = $users->{ $pull->{user}{login} };
    }

    write_json( $state_dir->child("users.json"), $users );
    write_json( $prs_file,                       $prs );
    return @queued;
}

# Keeps the last known mergeable state while GitHub answers UNKNOWN, which means
# that it is still working the state out.
sub open_pull_summary ( $pull, $users, $prs, $github_state ) {
    $github_state //= {};
    my $mergeable = $github_state->{mergeable} // "UNKNOWN";
    $mergeable = $prs->{ $pull->{number} }{mergeable} // $mergeable if $mergeable eq "UNKNOWN";
    return {
        pull_summary( $pull, $users )->%*,
        $github_state->%{qw( review_decision approved_by changes_requested_by )},
        mergeable    => $mergeable,
        head_sha     => $pull->{head}{sha},
        head_seen_at => head_seen_at( $prs->{ $pull->{number} }, $pull->{head}{sha} ),
    };
}

# Keeps the time of the first fetch that saw the head, because GitHub's pull
# request data has no time for the push.
sub head_seen_at ( $known, $sha ) {
    $known //= {};
    return $known->{head_seen_at}
      if ( $known->{head_sha} // "" ) eq $sha and $known->{head_seen_at};
    return now_iso();
}

sub pull_summary ( $pull, $users ) {
    my $login = $pull->{user}{login};
    return {
        number             => $pull->{number},
        title              => $pull->{title},
        author             => $login,
        author_name        => $users->{$login} // "",
        author_association => $pull->{author_association},
        url                => $pull->{html_url},
        state              => $pull->{merged_at} ? "merged" : $pull->{state},
        draft              => $pull->{draft}     ? 1        : 0,
        updated_at         => $pull->{updated_at},
    };
}

sub refresh_closed ( $github, $prs, $users, $is_open ) {
    for my $number ( grep +( !$is_open->{$_} and $prs->{$_}{state} eq "open" ), keys $prs->%* ) {
        $prs->{$number} = pull_summary( $github->pull($number), $users );
    }
    return;
}

sub queue_pull ( $github, $config, $users, $pull, $dir ) {
    my $number  = $pull->{number};
    my $details = $github->pull($number);
    my ( $diff, $omitted ) = reviewable_diff( $github, $config, $pull );
    $users->{ $pull->{user}{login} } //= $github->user_name( $pull->{user}{login} );
    my $too_large = ( not defined $diff or length $diff > $config->{max_diff_bytes} );
    my @commits   = map commit_summary($_), $github->pull_commits($number);
    my %entry     = (
        pull_summary( $pull, $users )->%*,
        body          => $pull->{body} // "",
        base_sha      => $pull->{base}{sha},
        head_sha      => $pull->{head}{sha},
        created_at    => $pull->{created_at},
        fetched_at    => now_iso(),
        additions     => $details->{additions},
        deletions     => $details->{deletions},
        changed_files => $details->{changed_files},
        diff_bytes    => defined $diff ? length $diff : undef,
        too_large     => $too_large    ? 1            : 0,
        omitted_files => $omitted,
        same_diff_as  => same_diff_as( $config, $number, $diff ),
        commits       => \@commits,
        discussion    => [ discussion( $github, $number ) ],
        issues        => [ linked_issues( $github, $config, $pull, @commits ) ],
    );
    $dir->mkpath;
    $dir->child("pr.diff")->spew_raw($diff) if not $too_large;
    my $commit_diffs =
      ( @commits > 1 and not $too_large ) ? reviewable_commit_diffs( $config, $pull ) : undef;
    $dir->child("commits.diff")->spew_raw($commit_diffs)
      if defined $commit_diffs and length $commit_diffs <= $config->{max_diff_bytes};
    write_json( $dir->child("pr.json"), \%entry );
    return \%entry;
}

sub reviewable_diff ( $github, $config, $pull ) {
    my $diff = $github->pull_diff( $pull->{number} );
    return ( $diff, [] ) if defined $diff and length $diff <= $config->{max_diff_bytes};
    try { return filtered_diff( $config, $pull->{base}{sha}, $pull->{head}{sha} ) }
    catch ($error) {
        # The pull request is still queued, as too large, so that one broken
        # diff can't stop every later fetch.
        warn "can't make a filtered diff for #$pull->{number}: $error";
        return ( $diff, [] );
    }
}

# Leaves the commit diffs out if git fails, instead of stopping the fetch,
# because the review still works from the combined diff without them.
sub reviewable_commit_diffs ( $config, $pull ) {
    try { return commit_diffs( $config, $pull->{base}{sha}, $pull->{head}{sha} ) }
    catch ($error) {
        warn "can't make the commit diffs for #$pull->{number}: $error";
        return undef;
    }
}

sub same_diff_as ( $config, $number, $diff ) {
    return undef if not defined $diff;
    my $state_dir = path( $config->{state_dir} );
    return undef unless    #
      my $sha = last_reviewed_head( $state_dir->child( reviews => $number ) );
    my $old_diff = $state_dir->child( queue => $number, $sha, "pr.diff" );
    return undef if not $old_diff->exists;
    return code_changes( $old_diff->slurp_raw ) eq code_changes($diff) ? $sha : undef;
}

sub last_reviewed_head ($reviews) {
    return undef if not $reviews->exists;
    my %reviewed_at =
      map +( $_->basename => read_json( $_->child("meta.json"), {} )->{reviewed_at} ),
      grep $_->child("review.json")->exists, $reviews->children;
    my ($newest) =
      sort { ( $reviewed_at{$b} // "" ) cmp( $reviewed_at{$a} // "" ) } keys %reviewed_at;
    return $newest;
}

# Leaves out index lines and hunk headers, because a rebase changes their blob
# hashes and line numbers even when the pull request's own changes stay the same.
sub code_changes ($diff) { $diff =~ s/^(?:index .*\n|\@\@ .*)//mgr }

sub commit_summary ($commit) { +{ sha => $commit->{sha}, message => $commit->{commit}{message} } }

sub discussion ( $github, $number ) {
    my @entries = (
        map( +{ kind => "comment", post_fields($_) }, $github->comments($number) ),
        map( review_comment($_),                      $github->review_comments($number) ),
        map( review($_),
            grep +( ( $_->{body} // "" ) =~ /\S/ or $_->{state} ne "COMMENTED" ),
            $github->reviews($number) ),
    );
    return sort { $a->{created_at} cmp $b->{created_at} } @entries;
}

sub post_fields ($post) {
    return (
        author     => $post->{user}{login},
        created_at => $post->{created_at} // $post->{submitted_at} // "",
        body       => $post->{body} // "",
    );
}

sub review_comment ($comment) {
    return {
        kind => "comment on a diff line",
        post_fields($comment),
        path => $comment->{path},
        line => $comment->{line} // $comment->{original_line},
    };
}

sub review ($review) { +{ kind => "review", post_fields($review), state => $review->{state} } }

# Leaves the issues out if GitHub fails, instead of stopping the fetch, because
# the review still works without them.
sub linked_issues ( $github, $config, $pull, @commits ) {
    try {
        my $text = join "\n", ( $pull->{body} // "" ) =~ s/<!--.*?-->//sgr,
          map $_->{message}, @commits;
        my %references = issue_references( $config->{repo}, $text );
        my @fixes      = uniq( $github->closing_issues( $pull->{number} ), $references{fixes}->@* );
        my %fixes      = map +( $_ => 1 ), @fixes;
        my @mentions   = grep !$fixes{$_}, $references{mentions}->@*;
        my @numbers    = grep $_ != $pull->{number}, uniq( @fixes, @mentions );
        my @issues = map +{ relation => ( $fixes{ $_->{number} } ? "fixes" : "mentions" ), $_->%* },
          $github->issues( splice @numbers, 0, 3 * $config->{max_linked_issues} );
        return splice @issues, 0, $config->{max_linked_issues};
    }
    catch ($error) {
        warn "can't fetch the issues of #$pull->{number}: $error";
        return;
    }
}

=head2 issue_references

    my %references = issue_references( "Perl/perl5", $text );

Returns the issue numbers that a pull request's description or commit messages
refer to, in the order in which they first appear: in C<fixes> those after a
keyword such as "Fixes" or "Closes", and in C<mentions> all of them. A reference
is C<GH #12>, C<issue #12>, a link to the issue, or C<#1234> with at least four
digits, because shorter ones are more often test numbers, and perl5's issues
with such low numbers are decades old. References to tickets of the old RT
tracker, such as C<[perl #107726]>, C<RT #107726> or C<rt.perl.org#107726>,
don't count, because RT's numbers are different from GitHub's.

=cut

sub issue_references ( $repo, $text ) {
    my $reference = qr{ \[? (?: \bperl \s* | \bRT \s* | rt\.perl\.org )?
                        (?: \bGH \s* )? (?: \bissues? \s+ )? \#\d+
                      | https://github\.com/\Q$repo\E/issues/\d+ }xi;
    my $fix_list = qr{ \b (?: fix(?:e[sd])? | close[sd]? | resolve[sd]? ) :? \s+
                        (?: part \s+ of \s+ )?
                        ( $reference (?: \s* (?: , \s* and | , | and ) \s* $reference )* ) }xi;
    my @fixes = map issue_numbers(/($reference)/g), $text =~ /$fix_list/g;
    return (
        fixes    => [ uniq(@fixes) ],
        mentions => [ uniq issue_numbers( $text =~ /($reference)/g ) ]
    );
}

sub issue_numbers (@references) {
    return map /(\d+)\z/, grep /\A\[?(?:GH|issue|https)|\d{4}/i,
      grep !/\A\[?(?:perl|RT)/i, @references;
}

1;
