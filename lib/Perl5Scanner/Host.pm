package Perl5Scanner::Host;
use strictures 2;
use experimental qw( signatures postderef );

use Exporter 'import';
use Fcntl ':flock';

our @EXPORT_OK = qw( lock_pipeline mount_once run_command );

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

1;
