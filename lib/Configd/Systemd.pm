package Configd::Systemd;

#ABSTRACT: What systemd loads for a unit, under a root or on the running system.

use 5.034;

use strict;
use warnings FATAL => 'all';
no autovivification;

use re '/aa';

use File::Basename ();

=head1 NAME

Configd::Systemd - what systemd loads for a unit, under a root or on the running
system.

=head1 SYNOPSIS

    use Configd::Systemd();

    my $systemd = Configd::Systemd->new( root => '/mnt/image' );

    if ( $systemd->has_unit('postfix.service') ) {
        my @start = $systemd->commands( 'postfix.service', 'ExecStart' );
    }

=head1 DESCRIPTION

A language whose unit depends on how the package lays its units out asks this
what the unit says.  It asks C<systemd-analyze cat-config>, which applies the
search path and the precedence of systemd itself: the unit file that wins, then
each C<.conf> drop-in of C<E<lt>unitE<gt>.d/>, in the order that systemd reads
them.  It is the one interface that does that under a root without a running
manager, so the same code serves C<--root> and the running system.
C<systemctl cat> refuses C<--root>.

cat-config searches F</etc/systemd/system>, F</run/systemd/system>,
F</usr/local/lib/systemd/system> and F</usr/lib/systemd/system>.  It does not
search F</lib/systemd/system>, which is a link to F</usr/lib> on a system with
a merged F</usr>.  systemd 259 finds no unit file for a masked unit, because a
link to F</dev/null> is not a regular file; systemd 255 prints the link.

=head1 METHODS

=head2 Configd::Systemd->new(%opts)

C<root> is the directory that systemd's paths are under, or the empty string
for the running system.

Returns a Configd::Systemd object.

    my $systemd = Configd::Systemd->new( root => '/mnt/image' );

=cut

sub new {
    my ( $class, %opts ) = @_;
    my $root = $opts{root} // q{};
    $root =~ s{/\z}{}sx;
    return bless { root => $root }, $class;
}

=head2 $systemd->cat_config($name)

The output of C<systemd-analyze cat-config> for the unit C<$name>, as text.  Dies
if it cannot run, or if it exits other than zero.

Returns a Str.

    my $text = $systemd->cat_config('postfix.service');

=cut

sub cat_config {
    my ( $self, $name ) = @_;

    my @command = ( 'systemd-analyze', '--no-pager' );
    push @command, "--root=$self->{root}" if length( $self->{root} ) > 0;
    push @command, 'cat-config', "systemd/system/$name";

    # Colors and hyperlinks would be escapes in the text, and a pager would wait
    # for a terminal.
    local $ENV{SYSTEMD_COLORS} = 0;
    local $ENV{SYSTEMD_URLIFY} = 0;
    local $ENV{SYSTEMD_PAGER}  = q{};

    # The list form starts no shell.  cat-config is the only reader of units
    # that applies systemd's precedence under a root, and it has no library.
    # Not IO::Pipe: when the exec fails, its child dies inside the eval of the
    # caller and runs on as a second copy of configd.  open reports the failure
    # here, unless the warning of the child is fatal, as it is under FATAL.
    no warnings qw{exec};
    open( my $fh, '-|', @command ) or die "Could not run @command: $!\n";    ## no critic (ProhibitPipeOpen, PreferredModules)
    my $text = join q{}, $fh->getlines();
    $fh->close() or die "@command failed: " . ( $! ? $! : 'exit ' . ( $? >> 8 ) ) . "\n";

    return $text // q{};
}

=head2 $systemd->unit($name)

What systemd loads for the unit C<$name>, as a hashref.  C<file> is the unit
file, or undef if there is none, and C<dropins> are its drop-ins, in the order
that systemd reads them.  Each is a hashref of its C<path>, its C<name>, which is
the name of its link where it was reached through one, and its C<text>.

Returns a HashRef.

    my $dropins = $systemd->unit('postfix.service')->{dropins};

=cut

sub unit {
    my ( $self, $name ) = @_;

    my %unit = ( file => undef, dropins => [] );
    my $current;
    my $previous_blank = 1;
    foreach my $line ( split m/\n/sx, $self->cat_config($name) ) {

        # A file starts at a line that names it, after a blank line, and
        # systemd 259 names a file reached through a link as "link -> file".
        my ( $link, $path ) = $line =~ m{\A[\#][ ](?:(/\S+)[ ]->[ ])?(/\S+)\z}sx;
        my $named = $link // $path;
        if ( $previous_blank && defined $named && _is_unit_path( $named, $name ) ) {
            $current = { path => $path, name => File::Basename::basename($named), text => q{} };
            if ( _is_dropin_path( $named, $name ) ) { push @{ $unit{dropins} }, $current }
            else                                    { $unit{file} = $current }
            $previous_blank = 0;
            next;
        }

        $previous_blank = length($line) == 0;
        $current->{text} .= "$line\n" if $current;
    }

    return \%unit;
}

# Whether $path is the unit file of $name or one of its drop-ins.
sub _is_unit_path {
    my ( $path, $name ) = @_;
    return File::Basename::basename($path) eq $name || _is_dropin_path( $path, $name );
}

sub _is_dropin_path {
    my ( $path, $name ) = @_;
    return $path =~ m{/\Q$name\E[.]d/[^/]+[.]conf\z}sx;
}

=head2 $systemd->has_unit($name)

Whether systemd finds a unit file for C<$name>.

Returns a Bool.

    my $found = $systemd->has_unit('postfix.service');

=cut

sub has_unit {
    my ( $self, $name ) = @_;
    return defined $self->unit($name)->{file} ? 1 : 0;
}

=head2 $systemd->commands($name, $key, $before)

The values of C<$key> in the C<[Service]> section of the unit C<$name>, in the
order that systemd runs them, from the unit file and then its drop-ins.  An
empty assignment throws away the values before it, as it does in systemd.  A
line that ends in a backslash is joined to the next.  The list is empty when
there is no such unit.

With C<$before>, only the drop-ins whose names sort before C<$before> are read.
That is what a drop-in named C<$before> follows, so it is how a drop-in finds
the commands that it replaces when it resets a list.

Returns a list of strings, one for each command.

    my @reload = $systemd->commands( 'postfix.service', 'ExecReload', '10-configd.conf' );

=cut

sub commands {
    my ( $self, $name, $key, $before ) = @_;

    my $unit = $self->unit($name);
    return () unless $unit->{file};

    my @dropins = @{ $unit->{dropins} };
    @dropins = grep { $_->{name} lt $before } @dropins if defined $before;

    my @values;
    foreach my $file ( $unit->{file}, @dropins ) {
        foreach my $value ( _values_in( $file->{text}, $key ) ) {
            if ( length($value) > 0 ) {
                push @values, $value;
            }
            else {
                @values = ();
            }
        }
    }

    return @values;
}

# Every value of $key in the [Service] section of the text of a unit file.  Not
# an INI reader such as Config::Tiny, which is not core and keeps one value of
# a key that a unit repeats to make a list.
sub _values_in {
    my ( $text, $key ) = @_;

    my $section = q{};
    my @values;
    foreach my $line ( split m/\n/sx, $text =~ s/[ \t]*\\\n[ \t]*/ /gsxr ) {
        next if $line =~ m/\A\s*(?:[\#;]|\z)/sx;

        if ( $line =~ m/\A\s*\[([^\]]+)\]\s*\z/sx ) {
            $section = $1;
            next;
        }
        next unless $section eq 'Service';

        my ( $name, $value ) = $line =~ m/\A\s*([^=\s]+)\s*=\s*(.*?)\s*\z/sx;
        next unless defined $name && $name eq $key;

        push @values, $value;
    }

    return @values;
}

=head1 SEE ALSO

L<Configd::Language::postfix>

L<systemd-analyze(1)>

L<systemd.unit(5)>

=cut

1;
