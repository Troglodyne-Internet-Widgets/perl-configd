package Configd::Unit;

#ABSTRACT: The systemd drop-in that rebuilds a language's files before the daemon reads them.

use 5.034;

use strict;
use warnings FATAL => 'all';

use re '/aa';

use File::Path qw{make_path};

use Configd::Language();
use Configd::Systemd();

=head1 NAME

Configd::Unit - the systemd drop-in that rebuilds a language's files before the
daemon reads them.

=head1 SYNOPSIS

    use Configd();
    use Configd::Unit();

    my $postfix = Configd->language('postfix');
    my $unit    = Configd::Unit->new( language => $postfix, configd => '/usr/bin/configd' );

    my @written = $unit->install();
    my $wrapped = $unit->installed();

=head1 DESCRIPTION

A generated file is only true until somebody edits it, and the file Configd
generates is the one every piece of documentation on the internet tells people
to edit.  Rather than trying to stop that, Configd regenerates the file at the
moment it matters: a systemd drop-in on the units the language names, running
C<configd build> before the daemon starts and again before it is told to reload.

The daemon therefore always reads what the fragments say, and an edit to the
generated file survives exactly until the next restart -- which is long enough
to test something and short enough that nobody comes to rely on it.

=head2 Why a drop-in rather than a unit of our own

Replacing the packaged unit means owning it: every upgrade that changes it is a
conflict to resolve, and a distribution that reworks how the service starts
breaks a copy that was accurate when it was made.  A drop-in in
C</etc/systemd/system/E<lt>unitE<gt>.d/> adds to whatever the package ships and
keeps working across an upgrade that rewrites it.

=head2 Ordering

systemd reads a drop-in after the unit, and C<ExecStartPre> and C<ExecReload>
lines in a drop-in are B<appended> to the ones the unit already has.  The
commands of each list run one after the other, in that order.  An appended
build therefore runs after the package's own reload command, which has already
told the daemon to read the file that the build is about to replace.  The same
goes for an C<ExecStartPre> command that reads the file, such as C<postfix check>.

So the drop-in empties each list with an empty assignment, runs the build
first, and then restates the commands of the package, read from the unit and
from the drop-ins whose names sort before this one (see
C<commands> in L<Configd::Systemd>).  The restated commands are
a copy, and a package upgrade that changes them leaves the copy behind.
C<installed()> is false while the drop-in differs from what C<render($name)>
gives now, so C<configd status> says so, and running C<configd adopt> again
writes the drop-in anew.

A daemon that does not reload (see L<Configd::Language/reloads()>) gets its
C<ExecReload> list left as the package has it.

=head2 Why the commands begin with C<+>

A hardened unit runs C<ExecStartPre> under everything it applies to the daemon
itself, and a modern packaged unit applies a great deal.  Ubuntu 24.04's
C<redis-server.service> is the example that taught us:

    User=redis
    NoExecPaths=/
    ExecPaths=/usr/bin/redis-server /usr/lib /lib
    SystemCallFilter=~@privileged

Under that, C</usr/bin/configd> is not an executable path at all -- systemd
answers C<status=203/EXEC> and, after five tries, leaves redis B<failed>.  Get
past that and the process is the C<redis> user with C<@privileged> syscalls
filtered, so writing into F</etc> and putting the file's ownership back are
C<SIGSYS> rather than C<EPERM>: the helper is killed and core-dumped mid-write.

The C<+> prefix runs the command with full privileges, outside C<User=>, the
namespace restrictions and the seccomp filter.  Regenerating a config file is
exactly the kind of setup step it exists for, and without it adopting a hardened
service takes that service down.

=cut

our $DROPIN = '10-configd.conf';

# The first line of every drop-in that configd writes, which is how it tells
# its own file from somebody else's of the same name.
my $MARKER = '# Installed by configd.';

=head1 METHODS

=head2 $class->new(%opts)

=over 4

=item * C<language> -- the L<Configd::Language> whose units these are.  Required.

=item * C<configd> -- the path to the C<configd> executable as the unit will
invoke it.  Defaults to C</usr/bin/configd>; systemd needs it absolute.

=item * C<root> -- write under here rather than C</>, for tests.  Taken from the
language when not given.

=back

Returns a Configd::Unit object.  Dies when no C<language> is given.

    my $unit = Configd::Unit->new( language => Configd->language('postfix') );

=cut

sub new {
    my ( $class, %opts ) = @_;

    die "A Configd::Unit needs a language\n" unless $opts{language};

    $opts{configd} //= '/usr/bin/configd';
    $opts{root}    //= $opts{language}->root() // q{};
    $opts{root} =~ s{/\z}{}sx;

    return bless {%opts}, $class;
}

=head2 $unit->dropin_dir($name)

Where the drop-ins of the unit C<$name> live.

Returns a Str, the path of the directory.

    my $dir = $unit->dropin_dir('postfix.service');

=cut

sub dropin_dir {
    my ( $self, $name ) = @_;
    return "$self->{root}/etc/systemd/system/$name.d";
}

=head2 $unit->render($name)

The text of the drop-in for the unit C<$name>.  It restates the commands of that
unit, so it differs from one unit to the next.

Returns a Str.

    my $text = $unit->render('postfix.service');

=cut

sub render {
    my ( $self, $name ) = @_;

    my $language = $self->{language}->name();
    my $configd  = $self->{configd};
    my @files    = map { $_->{path} } $self->{language}->files();
    my $list     = join( "\n", map { "#   $_" } @files );

    # A daemon with no reload of its own gets ExecStartPre only: see
    # Configd::Language::reloads.
    my @keys    = ( 'ExecStartPre', $self->{language}->reloads() ? ('ExecReload') : () );
    my $systemd = Configd::Systemd->new( root => $self->{root} );

    my @exec;
    foreach my $key (@keys) {
        my @package = $systemd->commands( $name, $key, $DROPIN );
        push @exec, "$key=", "$key=+$configd build $language", map { "$key=$_" } @package;
    }

    my $preamble = <<"UNIT";
$MARKER  Removing this file and running `systemctl daemon-reload`
# is all it takes to stop configd having anything to do with this service; the
# files below stay exactly as they were last generated.
#
$list
#
# Each of those is built from the directory of the same name with .d on the end.
# Edit the fragments, not the file: this rebuilds it on every start and reload.
#
# Each list is emptied so that the build runs before the commands of the
# package, which follow it as the package had them when configd wrote this.

[Service]
UNIT

    return $preamble . join( "\n", @exec ) . "\n";
}

=head2 $unit->install()

Write the drop-in for every unit the language names, returning the paths
written.

Returns a list of strings, one path for each drop-in.

    my @written = $unit->install();

=cut

sub install {
    my ($self) = @_;

    my @written;
    foreach my $name ( $self->{language}->units() ) {
        my $dir    = $self->dropin_dir($name);
        my $path   = "$dir/$DROPIN";
        my $wanted = $self->render($name);

        make_path($dir) unless -d $dir;

        my $current = -f $path ? Configd::Language::slurp($path) : undef;    ## no critic (ValuesAndExpressions::ProhibitFiletest_f)
        next if defined $current && $current eq $wanted;

        Configd::Language::spew( $path, $wanted );
        push @written, $path;
    }

    return @written;
}

=head2 $unit->retire()

Take the drop-in off each unit that the language could name and does not name
on this machine, returning the paths removed.  An upgrade of the package can
move the daemon to another unit, as postfix 3.9.1-7 does, and leave a drop-in
on the unit that is no longer used.  See
L<Configd::Language/possible_units()>.

Only a file that configd wrote is removed, never another drop-in, and never a
file of the same name that somebody else wrote.

Returns a list of strings, one path for each drop-in.

    my @removed = $unit->retire();

=cut

sub retire {
    my ($self) = @_;

    my %in_use = map { $_ => 1 } $self->{language}->units();
    return $self->_remove( grep { !$in_use{$_} } $self->{language}->possible_units() );
}

=head2 $unit->uninstall()

Take the drop-in back off every unit that the language could name, returning the
paths removed.  As with C<retire()>, only a file that configd wrote is removed.

The generated files are left where they are, because the service is running on
them.  C<Configd::Language::release> is what puts the originals back.

Returns a list of strings, one path for each drop-in.

    my @removed = $unit->uninstall();

=cut

sub uninstall {
    my ($self) = @_;
    return $self->_remove( $self->{language}->possible_units() );
}

# Remove the drop-in of configd from each unit named, returning the paths
# removed.
sub _remove {
    my ( $self, @names ) = @_;

    my @removed;
    foreach my $name (@names) {
        my $dir  = $self->dropin_dir($name);
        my $path = "$dir/$DROPIN";
        next unless -f $path;                                                 ## no critic (ValuesAndExpressions::ProhibitFiletest_f)
        next unless index( Configd::Language::slurp($path), $MARKER ) == 0;

        unlink $path or die "Could not remove $path: $!\n";
        push @removed, $path;

        # An empty .d directory is litter, but one holding somebody else's
        # drop-in is theirs.
        rmdir $dir;
    }

    return @removed;
}

=head2 $unit->installed()

Whether every unit this language names has the drop-in, as C<render($name)>
gives it now.  A drop-in that restates commands the package has since changed
does not count.  Nor does one that runs another C<configd>, so ask with the
C<configd> that installed it.

Returns a Bool.

    my $wrapped = $unit->installed();

=cut

sub installed {
    my ($self) = @_;

    my @units = $self->{language}->units();
    return 0 unless @units;

    foreach my $name (@units) {
        my $path = $self->dropin_dir($name) . "/$DROPIN";
        return 0 unless -f $path;                                                  ## no critic (ValuesAndExpressions::ProhibitFiletest_f)
        return 0 unless Configd::Language::slurp($path) eq $self->render($name);
    }

    return 1;
}

=head1 SEE ALSO

L<Configd::Language>

=cut

1;
