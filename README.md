# perl5scanner

LLM review reports for pull requests to [Perl/perl5](https://github.com/Perl/perl5), linked from GitHub by a script that contains no LLM.

The perl5 AI policy lets only people post on the project, and only text that doesn't read as LLM output. This tool keeps the LLM away from every post button:

1. **fetch** (Perl) saves the first post, commit messages, discussion and diff of each new pull request revision, and the issues it fixes or mentions, with their discussions.
2. **review** runs Claude Code on those files. It may read them and a checkout of blead, and run read-only git commands on that checkout through [bin/git-mcp](bin/git-mcp), which allows only listed subcommands and options and runs git without a shell. It gets no shell, no network, no file writes and no GitHub token. Its answer is the report. Every revision is reviewed twice, independently, because two reviews find more problems than one. A third run with the same limits checks the findings of both, drops those it can refute or that ask for nothing, and merges the rest into the report that is shown. The merge is inspired by [PAAD](https://github.com/Ovid/paad) by Ovid, whose `/agentic-review` also has several reviewers and then checks their findings against the code. After a push to a reviewed pull request, another run checks each finding of the previous push's report against the new code, and adds those that are still there and that the new review missed. Another one rates from 0 to 10 how much Perl users would care about the pull request, and a last one tags the platforms and compilers that the change is limited to, and those it might break.
3. **render** (Perl) turns the reports into static web pages and an index, and writes Atom feeds of finished reviews, one for all pull requests and one per author. LLM text goes through CommonMark's safe mode, which drops raw HTML and unsafe links, and every page has a Content-Security-Policy that allows no script, except the index's own sorting script, allowed by its hash.
4. **post** (Perl) posts one fixed comment per pull request with the link to its report. It never posts LLM text. It only records dry runs until `post_enabled` is set.

A pull request's content is untrusted input. If it contains a prompt injection, the worst it can do is spoil its own report.

## Layout

Everything runs in a Debian chroot, as two users:

- `p5review` (uid 2101) runs Claude Code. It has no GitHub token. The Claude Code token lives outside the chroot, readable only by root, and reaches the review step as file descriptor 3.
- `p5post` (uid 2102) runs fetch, render and post, and holds the GitHub token. It never runs an LLM.

State is kept in `/var/lib/perl5scanner` inside the chroot:

| Path | Owner | Content |
| --- | --- | --- |
| `queue/<number>/<sha>/pr.json`, `pr.diff` | p5post | what fetch saved |
| `prs.json` | p5post | title, author and state of every known pull request |
| `perl5` | p5post | checkout of blead with full history and tags (about 400 MB), for the reviewer to read |
| `perl5-prs.git` | p5post | blobless clone of perl5, for diffs too large for GitHub or `max_diff_bytes` |
| `reviews/<number>/<sha>/` | p5review | `pr.md`, `pr.diff`, `commits.diff`, `issues.md`, `review.json`, `meta.json`, `claude.json`, `second.json`, `second-claude.json`, `merge.json`, `merge-claude.json`, `consolidate.json`, `consolidate-claude.json`, `impact.json`, `impact-claude.json`, `platforms.json`, `platforms-claude.json`; older ones have `filter.json` instead of the second review and the merge |
| `disk-space.json` | p5post | the free disk space, measured once a minute at first and at growing intervals of up to six hours later, for the pipeline panel's estimate of when the drive is full |
| `posted.json` | p5post | what post did per pull request |

The pages go to `/out` in the chroot, a bind mount of the web server's document root.

## Configuration

`/etc/perl5scanner.json` in the chroot; see [deploy/config.example.json](deploy/config.example.json). Keys left out take the defaults in `lib/Perl5Scanner/Files.pm`. Limits: `max_new_per_run` revisions waiting for review, above which fetch queues no new pull requests (pushes to reviewed pull requests are always queued), `max_reviews_per_day` first reviews started in any 24 hours (`review_boost`, with `extra`, `from` and `until`, allows that many more in that period, which don't count against the limit), `max_diff_bytes` per diff, `review_attempts` per revision, `max_linked_issues` issues per revision, and `max_issue_chars` per issue thread, beyond which comments in the middle of the thread are left out. When a diff is larger than `max_diff_bytes`, or too large for GitHub to send, fetch makes it from a git clone instead, without `cpan/` and generated files, and the limit applies to what is left.

The review prompt is [prompt.md](prompt.md), the merge prompt [merge-prompt.md](merge-prompt.md), the consolidation prompt [consolidate-prompt.md](consolidate-prompt.md), the impact prompt [impact-prompt.md](impact-prompt.md), the platform prompt [platform-prompt.md](platform-prompt.md). The Claude Code permissions are in [deploy/claude-settings.json](deploy/claude-settings.json), and the git tool's MCP server is configured in [deploy/claude-mcp.json](deploy/claude-mcp.json).

## Setup

On a Debian host with a 64-bit kernel, as root:

1. Create the chroot with debootstrap (`--variant=minbase`) and install `ca-certificates curl git libcommonmark-perl libpithub-perl libcpanel-json-xs-perl libpath-tiny-perl libfeature-compat-try-perl libstrictures-perl libmu-perl perl-openssl-defaults libmojolicious-perl libcryptx-perl libipc-run-perl liburi-perl libxml-atom-simplefeed-perl libfilesys-df-perl libstatistics-linefit-perl cpanminus make`. Then install [MCP](https://metacpan.org/dist/MCP) from CPAN: `cpanm --notest MCP` installs its pure-Perl dependencies and then stops, because MCP asks for CryptX 0.087 and Debian trixie has 0.085, which works for the stdio server. So install MCP itself from the unpacked tarball that cpanm left in `~/.cpanm/latest-build` with `perl Makefile.PL && make install`.
2. In the chroot, create the users `p5review` (2101) and `p5post` (2102), and install Claude Code as `p5review` with Anthropic's installer.
3. Clone this repository to `/opt/perl5scanner` in the chroot as root, so that nobody else can write to it, because root on the host runs `deploy/run` from there. To update, run `git -C /opt/perl5scanner pull` in the chroot while holding `/run/lock/p5review.lock`, so that no pipeline run starts halfway through.
4. Write `/etc/perl5scanner.json` in the chroot.
5. Put the Claude Code token (from `claude setup-token`) into `/srv/p5review/claude-token` on the host, mode 600, owned by root. For posting, put a GitHub token into `/home/p5post/.github-token` in the chroot, mode 600, owned by p5post.
6. Create the document root (`/var/www/p5review`), owned by uid 2102, and add the vhost from [deploy/lighttpd.conf](deploy/lighttpd.conf).
7. Install [deploy/cron](deploy/cron) as `/etc/cron.d/p5review`.

`deploy/run` mounts what the chroot needs (`/proc`, `/dev`, the document root) and runs the four steps in order, each as its user, under a lock. `deploy/disk-space` runs every minute without that lock, so that the drive is also measured during long runs, and decides by itself whether a measurement is due.

After a change to the prompts, [deploy/redo-open](deploy/redo-open) reviews all open pull requests again, next to the normal runs.

## Tests

    prove -l t

The tests use a fake GitHub client and a fake `claude` command, so they need no network.
