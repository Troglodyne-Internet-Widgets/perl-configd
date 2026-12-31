package Test::Configd;

use 5.034;

use strict;
use warnings FATAL => 'all';

use re '/aa';

use parent qw{Exporter};

use File::Path qw{make_path};
use File::Temp qw{tempdir};

use Test::MockModule;

use Configd::Language();
use Configd::Systemd();    ## no critic (ProhibitUnusedImports) -- its cat_config has to exist to be replaced

our @EXPORT_OK = qw{scratch fragment postfix_unit postfix_template};

=head1 NAME

Test::Configd - the fixture the tests share: a root with a postfix in it

=head1 SYNOPSIS

    use Test::Configd qw{scratch fragment};

    my $root = scratch();
    fragment( $root, 'main.cf', '50-example.cf', "mydestination = example.com\n" );

=head1 A FAKE SYSTEMD

Loading this module replaces C<cat_config> of L<Configd::Systemd> with a fake
for the life of the test, so that no test runs C<systemd-analyze>.  The fake
answers from the files under the root, in the format of systemd 255: the unit
file of the first directory that has one, then the C<.conf> drop-ins of every
directory by name, where an earlier directory hides a drop-in of the same name
in a later one.

=cut

my @UNIT_DIRS = qw{
  /etc/systemd/system
  /run/systemd/system
  /usr/local/lib/systemd/system
  /usr/lib/systemd/system
};

sub _cat_config {
    my ( $self, $name ) = @_;
    my $root = $self->{root};

    my @files;
    foreach my $dir (@UNIT_DIRS) {
        next unless -f "$root$dir/$name";    ## no critic (ValuesAndExpressions::ProhibitFiletest_f)
        push @files, "$root$dir/$name";
        last;
    }
    my $out = @files ? q{} : "# Main configuration file systemd/system/$name not found\n";

    my %dropin;
    foreach my $dir ( reverse @UNIT_DIRS ) {
        opendir( my $dh, "$root$dir/$name.d" ) or next;
        $dropin{$_} = "$root$dir/$name.d/$_" for grep { m/[.]conf\z/sx } readdir $dh;
        closedir $dh;
    }
    push @files, @dropin{ sort keys %dropin };

    return $out . join( "\n", map { "# $_\n" . Configd::Language::slurp($_) } @files );
}

my $systemd = Test::MockModule->new( 'Configd::Systemd', no_auto => 1 );
$systemd->redefine( cat_config => \&_cat_config );

=head1 FUNCTIONS

=head2 scratch()

A temporary root holding the main.cf and master.cf a freshly installed postfix
has, at the modes a real one has them: 0644 and 0600.  Cleaned up with the
process.

=cut

sub scratch {
    my $root = tempdir( CLEANUP => 1 );
    make_path("$root/etc/postfix");

    Configd::Language::spew( "$root/etc/postfix/main.cf", <<'CF' );
# See /usr/share/postfix/main.cf.dist for a commented, fuller version.
myhostname = mail.example.com
mydestination = $myhostname, localhost
smtpd_recipient_restrictions = permit_mynetworks, reject_unauth_destination
CF

    Configd::Language::spew( "$root/etc/postfix/master.cf", <<'CF' );
# service type  private unpriv  chroot  wakeup  maxproc command
smtp      inet  n       -       y       -       -       smtpd
CF

    chmod 0o644, "$root/etc/postfix/main.cf";
    chmod 0o600, "$root/etc/postfix/master.cf";

    return $root;
}

=head2 fragment($root, $file, $name, $text)

Drop a fragment into one of those files' fragment directories.

=cut

sub fragment {
    my ( $root, $file, $name, $text ) = @_;

    make_path("$root/etc/postfix/$file.d");
    Configd::Language::spew( "$root/etc/postfix/$file.d/$name", $text );

    return;
}

=head2 postfix_unit($root, $layout, $dir)

Install the C<postfix.service> that the package ships, in C<$dir> under the
root, or in F</usr/lib/systemd/system> if C<$dir> is not given.

C<$layout> is C<instances> or C<single>.  C<instances> is the oneshot wrapper
of the packages before 3.9.1-7, as Ubuntu 24.04 has it: its ExecStart is
F</bin/true>, and the daemon is C<postfix@-.service>.  C<single> is the unit of
3.9.1-7 and later, as Ubuntu 26.04 has it, which runs the daemon itself.  Both
are the real units, with the comments and the hardening taken out.

=cut

my %UNIT_OF = (
    instances => <<'UNIT',
[Unit]
Description=Postfix Mail Transport Agent
Documentation=man:postfix(1)
Conflicts=sendmail.service exim4.service
ConditionPathExists=/etc/postfix/main.cf

[Service]
Type=oneshot
RemainAfterExit=yes
ExecStart=/bin/true
ExecReload=/bin/true

[Install]
WantedBy=multi-user.target
UNIT
    single => <<'UNIT',
[Unit]
Description=Postfix Mail Transport Agent (main/default instance)
Documentation=man:postfix(1)
After=network.target nss-lookup.target
ConditionPathExists=/etc/postfix/main.cf
Conflicts=postfix@-.service

[Service]
Type=forking
Environment=MAIL_CONFIG=/etc/postfix
ExecStartPre=+postfix check
ExecStart=postfix debian-systemd-start
ExecStop=postfix stop
ExecReload=postfix reload

[Install]
WantedBy=multi-user.target
UNIT
);

sub postfix_unit {
    my ( $root, $layout, $dir ) = @_;

    my $text = $UNIT_OF{$layout} // die "No postfix.service for the layout '$layout'\n";
    $dir //= '/usr/lib/systemd/system';

    make_path("$root$dir");
    Configd::Language::spew( "$root$dir/postfix.service", $text );

    return "$root$dir/postfix.service";
}

=head2 postfix_template($root)

Install the C<postfix@.service> of the packages before 3.9.1-7, as Ubuntu 24.04
has it, in F</usr/lib/systemd/system> under the root, and return its path.  It
is the real unit, with its comments taken out.

=cut

sub postfix_template {
    my ($root) = @_;

    make_path("$root/usr/lib/systemd/system");
    Configd::Language::spew( "$root/usr/lib/systemd/system/postfix\@.service", <<'UNIT' );
[Unit]
Description=Postfix Mail Transport Agent (instance %i)
Documentation=man:postfix(1)
PartOf=postfix.service
Before=postfix.service
ReloadPropagatedFrom=postfix.service
After=network-online.target nss-lookup.target
Wants=network-online.target

[Service]
Type=forking
GuessMainPID=no
ExecStartPre=/usr/lib/postfix/configure-instance.sh %i
ExecStart=/usr/sbin/postmulti -i %i -p start
ExecStop=/usr/sbin/postmulti -i %i -p stop
ExecReload=/usr/sbin/postmulti -i %i -p reload

[Install]
WantedBy=multi-user.target
UNIT

    return "$root/usr/lib/systemd/system/postfix\@.service";
}

1;
