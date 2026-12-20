package Perl5Scanner::Host;
use strictures 2;
use experimental qw( signatures postderef );

use Exporter 'import';
use Fcntl qw( :flock F_SETFD );
use POSIX ();

our @EXPORT_OK = qw( lock_pipeline mount_once run_command run_in_chroot );

=head1 NAME

Perl5Scanner::Host - helpers for the scripts that root runs on the host, outside the chroot

=head1 SYNOPSIS

    use Perl5Scanner::Host qw( lock_pipeline mount_once run_command );
    exit unless    #
      my $lock = lock_pipeline(0);
    mount_once( $root, "proc", "proc", "-t", "proc" );
    run_command( "systemctl", "reload", "lighttpd" );

The host runs an older Perl (5.24 on Debian 9) than the chroot, so this module
and the scripts using it stick to modules that it has: no C<Mu>, no
C<Feature::Compat::Try>, no indented heredocs.

=head2 lock_pipeline

    my $lock = lock_pipeline($wait_seconds);

Takes the lock that the pipeline and the certificate renewal share, so that
they don't set up the chroot's mounts at the same time. Waits up to
C<$wait_seconds>, or not at all for 0, and returns the lock's filehandle, which
holds the lock until it is closed, or undef if the lock stayed taken.

=cut

sub lock_pipeline ($wait_seconds) {
    die "can't open the pipeline lock: $!\n" unless    #
      open my $lock, ">", "/run/lock/p5review.lock";
    for ( 0 .. $wait_seconds ) {
        return $lock if flock $lock, LOCK_EX | LOCK_NB;
        sleep 1 if $_ < $wait_seconds;
    }
    return undef;
}

=head2 mount_once

    mount_once( $root, $source, $mount_point, @mount_options );

Mounts C<$source> at C<$mount_point> inside the chroot at C<$root>, unless
something is mounted there already.

=cut

sub mount_once ( $root, $source, $mount_point, @options ) {
    my $target = "$root/$mount_point";
    return if system( "mountpoint", "-q", $target ) == 0;
    run_command( "mount", @options, $source, $target );
    return;
}

=head2 run_command

    run_command(@command);

Runs a command and dies if it fails.

=cut

sub run_command (@command) {
    return if system(@command) == 0;
    die "@command failed: " . ( $? == -1 ? $! : "exit status $?" ) . "\n";
}

=head2 run_in_chroot

    my $status = run_in_chroot( $root, 2101, "/opt/perl5scanner/bin/review",
        token_on_fd3 => "/srv/p5review/claude-token",
        config       => "/etc/perl5scanner.json",
    );

Runs a program inside the chroot as the given user, with a clean environment, and
returns its wait status. Both options can be left out: the file with the Claude
Code token, which the program gets as file descriptor 3, and the configuration
that the program reads instead of the normal one, as a path in the chroot.

=cut

sub run_in_chroot ( $root, $uid, $program, %options ) {
    my $home    = home_of( $root, $uid );
    my @command = (
        "chroot",         "--userspec=$uid:$uid", "$root", "/usr/bin/env", "-i",    #
        "HOME=$home",     "PATH=$home/.local/bin:/usr/bin:/bin",                    #
        "LC_ALL=C.UTF-8", "DISABLE_AUTOUPDATER=1",
        ( $options{config} ? "PERL5SCANNER_CONFIG=$options{config}" : () ), $program
    );
    my $pid = fork // die "can't fork for $program: $!\n";
    exec_with_token( $options{token_on_fd3}, @command ) if not $pid;
    waitpid $pid, 0;
    return $?;
}

sub home_of ( $root, $uid ) {
    my $entry = `chroot '$root' getent passwd $uid`;
    die "no user $uid in the chroot\n" if not $entry;
    return ( split /:/, $entry )[5];
}

# The Claude Code token reaches bin/review as file descriptor 3, so that it never
# shows up in a command line or in a file that the reviewing user can read.
sub exec_with_token ( $token_file, @command ) {
    # Declared out here, because Perl would close descriptor 3 along with the handles
    # at the end of the block.
    my ( $token, $fd3 );
    if ($token_file) {
        POSIX::_exit(126) unless    #
          open $token, "<", $token_file;
        POSIX::_exit(126) unless    #
          defined POSIX::dup2( fileno $token, 3 );
        # Perl marks descriptors above 2 close-on-exec, and dup2 keeps that mark
        # when the token already landed on 3.
        open $fd3, "<&=", 3;
        fcntl $fd3, F_SETFD, 0;
    }
    # The braces tell Perl that falling through after a failed exec is intended.
    { exec @command }
    POSIX::_exit(127);
}

1;
