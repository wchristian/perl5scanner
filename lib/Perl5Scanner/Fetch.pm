package Perl5Scanner::Fetch;
use strictures 2;
use experimental qw( signatures postderef );

use Exporter 'import';
use Feature::Compat::Try;
use Path::Tiny 'path';
use Perl5Scanner::Fetch::FilteredDiff 'filtered_diff';
use Perl5Scanner::Files qw( read_json write_json now_iso );
use Perl5Scanner::Review 'pending_reviews';

our @EXPORT_OK = qw( fetch_pulls );

=head1 NAME

Perl5Scanner::Fetch - queue pull requests for review

=head1 SYNOPSIS

    my @queued = fetch_pulls( github => $github, config => $config );

Queues open, non-draft pull requests that were never queued before, newest
first, until C<max_new_per_run> are waiting for review. Each pull request is
reviewed once: later pushes and comments don't queue it again.

A queue entry is C<queue/E<lt>numberE<gt>/E<lt>head shaE<gt>/pr.json> and
C<pr.diff> under the state directory. C<pr.json> holds the pull request's
metadata, diff size, commits and its whole discussion: conversation comments,
comments on diff lines and reviews. Diffs larger than C<max_diff_bytes>, or too
large for GitHub to send, are made from git instead, without the files listed in
C<omitted_files> (see L<Perl5Scanner::Fetch::FilteredDiff>). If that is still
too large, or git fails, no diff is saved, and C<pr.json> marks it as too large.

Also keeps C<prs.json> up to date: title, author and state of every pull request
that is open or has been queued, so that the index can show which ones were
merged or closed since, and caches authors' display names in C<users.json>.

Returns the queued entries' C<pr.json> data.

=cut

sub fetch_pulls (%args) {
    my ( $github, $config ) = @args{qw( github config )};
    my $state_dir = path( $config->{state_dir} );
    my $prs_file  = $state_dir->child("prs.json");
    my $prs       = read_json( $prs_file,                       {} );
    my $users     = read_json( $state_dir->child("users.json"), {} );

    my @open = sort { $b->{number} <=> $a->{number} } $github->open_pulls;
    $prs->{ $_->{number} } = pull_summary( $_, $users ) for @open;
    refresh_closed( $github, $prs, $users, { map +( $_->{number} => 1 ), @open } );

    my $room = $config->{max_new_per_run} - pending_reviews($config);
    my @queued;
    for my $pull ( grep !$_->{draft}, @open ) {
        last if @queued >= $room;
        next if $state_dir->child( queue => $pull->{number} )->exists;
        my $dir = $state_dir->child( queue => $pull->{number}, $pull->{head}{sha} );
        push @queued, queue_pull( $github, $config, $users, $pull, $dir );
        $prs->{ $pull->{number} }{author_name} = $users->{ $pull->{user}{login} };
    }

    write_json( $state_dir->child("users.json"), $users );
    write_json( $prs_file,                       $prs );
    return @queued;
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
        commits       => [ map commit_summary($_), $github->pull_commits($number) ],
        discussion    => [ discussion( $github, $number ) ],
    );
    $dir->mkpath;
    $dir->child("pr.diff")->spew_utf8($diff) if not $too_large;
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

1;
