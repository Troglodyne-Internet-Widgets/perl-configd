package Configd::Language::ossec;    ## no critic (NamingConventions::Capitalization) -- the name is the name of the service, which is how a language is picked on the command line

#ABSTRACT: ossec.conf, which is one XML file that every daemon of OSSEC reads, with no directory beside it.

use 5.034;

use strict;
use warnings FATAL => 'all';
no autovivification;

use re '/aa';

use XML::LibXML ();

use parent qw{Configd::Language};

=head1 NAME

Configd::Language::ossec - ossec.conf, which is one XML file that every daemon
of OSSEC reads, with no directory beside it.

=head1 SYNOPSIS

    use Configd();

    Configd->adopt('ossec');
    Configd->build('ossec');

=head1 DESCRIPTION

Every daemon of OSSEC reads F</var/ossec/etc/ossec.conf>, and nothing else.  Its
one include is for rule files, inside C<< <rules> >>.  So the file becomes
generated, and a fragment is a file of its own.

A fragment is XML in the form of F<ossec.conf> itself:

    <ossec_config>
      <global>
        <email_notification>no</email_notification>
      </global>
      <localfile/>
      <remote>
        <connection>syslog</connection>
        <port>10514</port>
      </remote>
    </ossec_config>

=head2 How the file is merged

The file is a root element C<< <ossec_config> >> holding sections, and the
sections are of two kinds.

A section that appears once, such as C<< <global> >>, is a set of settings.
Each child element is a directive, keyed by the section and its own name, as
C<global/email_notification>, and the later fragment wins.  Some children are
lists, such as each C<< <include> >> of C<< <rules> >> and each
C<< <white_list> >> of C<< <global> >>: each fragment adds to them, in the
order that they were first seen, so the rule files of the package keep their
order and the includes of a fragment come after them.

A section that can appear many times, such as C<< <localfile> >> or
C<< <remote> >>, is a list of whole blocks, and each fragment adds blocks to it.
So is a section that this language does not know, so that nothing in it is lost.

Two blocks or children that say the same thing are one, so a fragment can repeat
what is already there.  An empty element clears its list, as an empty value
does in every language: an empty C<< <localfile/> >> drops every
C<< <localfile> >> of the fragments before it, and anything after it adds to
nothing.  The package's example configuration is the case: it watches log
files that a distribution does not have, and whitelists addresses of the
network of its author.

Comments are left out of the generated file, as in every language.

=head2 What it reads, and with what

L<XML::LibXML>, the one module here that is not in core perl.  The rest of
configd runs on core perl alone, because it stands between a service and its
start.  This language needs a real parser, and only a guest that installs
OSSEC has F<ossec.conf> to adopt, so the same install brings the parser:
F<libxml-libxml-perl> on Debian and Ubuntu, F<perl-XML-LibXML> on the
distributions of Red Hat.  F<metamerge.yml> declares it.

The file is read inside an element of its own, because the package writes more
than one C<< <ossec_config> >> in it, and a document has one root.  The parser
fetches nothing from the network and expands no entity.  The package also
writes two hyphens inside a comment, which XML forbids and OSSEC reads, and
C<document> below says what is done about that.

=head1 METHODS

=head2 files()

F</var/ossec/etc/ossec.conf>, 0660 root:ossec as the package ships it, if it has
to be created.

Returns a list of one hashref, as L<Configd::Language/files()> says.

    my ($file) = Configd->language('ossec')->files();

=head2 units()

C<ossec.service>.  The package ships an init script, and systemd generates the
unit from it.  A drop-in applies to a generated unit as to any other.

Returns a list of strings.

    my @units = Configd->language('ossec')->units();

=head2 reloads()

False.  C<ossec-control> has no reload, so a change wants a restart.

Returns a Bool.

    my $reloads = Configd->language('ossec')->reloads();

=cut

sub files {
    return ( { path => '/var/ossec/etc/ossec.conf', mode => 0o660, owner => 'root:ossec' } );
}

sub units {
    return ('ossec.service');
}

sub reloads {
    return 0;
}

# The sections that appear once, each with the children that are lists.  Every
# other section is a list of blocks.
my %SINGLE = (
    global    => { map { $_ => 1 } qw{white_list email_to} },
    rules     => { map { $_ => 1 } qw{include list decoder} },
    syscheck  => { map { $_ => 1 } qw{directories ignore nodiff registry_ignore windows_registry} },
    rootcheck => { map { $_ => 1 } qw{system_audit windows_audit windows_apps windows_malware} },
    alerts    => {},
    client    => {},
);

=head2 accumulates($key)

True for a section that can appear many times, and for a child that is a list,
as L</How the file is merged> says.

Returns a Bool.

    my $joins = Configd->language('ossec')->accumulates('rules/include');

=cut

sub accumulates {
    my ( $self, $key ) = @_;

    my ( $section, $child ) = sections($key);
    return $SINGLE{$section}         ? 0 : 1 unless defined $child;
    return $SINGLE{$section}{$child} ? 1 : 0;
}

=head2 separator($key)

A line break, between the elements of a list.

Returns a Str.

    my $separator = Configd->language('ossec')->separator('rules/include');

=cut

sub separator {
    return "\n";
}

=head2 $language->items($key, $value)

The elements in C<$value>, each as one line of XML.

    my @items = $language->items($key, $value);

Returns a list of strings.

=cut

sub items {
    my ( $self, $key, $value ) = @_;
    return () unless defined $value;
    return map { $_->{text} } elements($value);
}

=head2 parse($text)

The directives of a fragment, as L</How the file is merged> says.  Dies on text
that it cannot read, or on a root element other than C<< <ossec_config> >>.

Returns an ArrayRef[HashRef], as L<Configd::Language/parse($text)> says.

    my $directives = $language->parse("<ossec_config><global/></ossec_config>\n");

=cut

sub parse {
    my ( $self, $text ) = @_;

    my @directives;
    foreach my $root ( elements($text) ) {
        die "<$root->{name}> is not <ossec_config>, which is the root of ossec.conf.\n" unless $root->{name} eq 'ossec_config';
        foreach my $section ( children( $root->{node} ) ) {
            if ( !$SINGLE{ $section->{name} } ) {
                push @directives, { key => $section->{name}, value => $section->{empty} ? q{} : $section->{text} };
                next;
            }
            foreach my $child ( children( $section->{node} ) ) {
                push @directives, { key => "$section->{name}/$child->{name}", value => $child->{empty} ? q{} : $child->{text} };
            }
        }
    }
    return \@directives;
}

=head2 emit($directives)

One C<< <ossec_config> >> holding every section, in the order that each was
first seen, with the children of a section that appears once together in it,
written by L<XML::LibXML> with one element to a line.

Returns a Str.

    my $xml = $language->emit($directives);

=cut

sub emit {
    my ( $self, $directives ) = @_;

    my ( @order, %items );
    foreach my $directive (@$directives) {
        my ($section) = sections( $directive->{key} );
        push @order, $section unless $items{$section};
        my ( $key, $value ) = @{$directive}{qw{key value}};
        my @new;
        if ( $self->accumulates($key) ) {
            @new = $self->items( $key, $value );
        }
        elsif ( length( $value // q{} ) > 0 ) {
            @new = ($value);
        }
        push @{ $items{$section} }, @new;
    }

    my $doc  = XML::LibXML::Document->new( '1.0', 'UTF-8' );
    my $root = $doc->createElement('ossec_config');
    $doc->setDocumentElement($root);
    foreach my $section (@order) {
        my @items = @{ $items{$section} };
        next unless @items;
        my $parent = $root;
        if ( $SINGLE{$section} ) {
            $parent = $doc->createElement($section);
            $root->appendChild($parent);
        }
        foreach my $item (@items) {
            foreach my $element ( elements($item) ) {
                $parent->appendChild( $doc->importNode( $element->{node} ) );
            }
        }
    }
    return $root->toString(1) . "\n";
}

=head2 header($file)

The header of every language, as an XML comment.

Returns a Str.

    my $comment = $language->header($file);

=cut

sub header {
    my ( $self, $file ) = @_;

    # An XML comment cannot hold two hyphens in a row.
    my $text = $self->SUPER::header($file) =~ s/^\#[ ]?//gmsxr =~ s/-{2,}/-/gsxr;
    return "<!--\n$text-->\n";
}

=head1 FUNCTIONS

=head2 sections($key)

The section of a directive's key, and the child, or undef for a key that names a
whole section.

    my ($section, $child) = sections($key);

Returns a list of strings, the section and then the child.

=cut

sub sections {
    my ($key) = @_;

    my $slash = index( $key, q{/} );
    return ($key) if $slash < 0;
    return ( substr( $key, 0, $slash ), substr( $key, $slash + 1 ) );
}

=head2 elements($xml)

The elements at the top level of C<$xml>, in order, each a hashref of C<name>,
C<node>, the element with its comments and the space between its tags taken
out, C<text>, that element as one line of XML, and C<empty>, true for an
element with no content and no attributes.  Dies on XML that does not parse,
and on text outside an element.

    my @elements = elements($xml);

Returns a list of hashrefs.

=cut

# No network, no entities and no DTD: a fragment is configuration, not a
# document that may fetch others.
my $PARSER = XML::LibXML->new( no_network => 1, expand_entities => 0, load_ext_dtd => 0 );

# The code of libxml2 for two hyphens inside a comment, and how many of them one
# file may have.
my $HYPHENS_IN_COMMENT = 80;
my $MOST_HYPHENS       = 1000;

sub elements {
    my ($xml) = @_;
    return () unless defined $xml && $xml =~ m/\S/sx;
    return children( document($xml)->documentElement );
}

=head2 document($xml)

C<$xml> parsed inside an element of its own, because the package writes more
than one C<< <ossec_config> >> in the file, and a document has one root.  A
declaration at the start, C<< <?xml ...?> >>, is left out, because XML allows
it only at the start of a document.

XML forbids two hyphens inside a comment, and the package writes them, as in
C<< <!-- Frequency that syscheck is executed -- default every 20 hours --> >>.
OSSEC reads a comment up to the next C<< --> >>.  So where libxml2 reports
those two hyphens and nothing else, this puts a space between them at the line
and column that libxml2 gives, and parses again.  The comment is dropped from
the merge either way, and C<00-original> keeps the file as it was.  Dies on any
other error.

    my $doc = document($xml);

Returns an XML::LibXML::Document object.

=cut

sub document {
    my ($xml) = @_;

    # One line before the text, so that a line of libxml2 is one past a line of
    # the text, and a column is a column.
    my @lines    = split m/\n/sx, $xml =~ s/\A\s*<\?xml[^>]*\?>//sxr, -1;
    my $attempts = 0;
    while ( $attempts++ <= $MOST_HYPHENS ) {
        my $doc = eval { $PARSER->load_xml( string => join( "\n", '<configd>', @lines, '</configd>' ) ) };
        return $doc if $doc;

        my ( @errors, $other );
        for ( my $error = $@; ref $error; $error = $error->_prev ) {
            unshift @errors, $error;
            $other = 1 if $error->code != $HYPHENS_IN_COMMENT;
        }
        die 'Cannot read the XML: ' . ( ref $@ ? $@->message : $@ ) =~ s/\s+\z//sxr . "\n" if !@errors || $other;

        my ($first) = @errors;
        my $hyphens = hyphens( \@lines, $first->line - 2, $first->column );
        die 'Cannot read the XML: ' . $first->message =~ s/\s+\z//sxr . "\n" unless defined $hyphens;
        substr( $lines[ $first->line - 2 ], $hyphens, 2, '- -' );
    }
    die "Cannot read the XML: more than $MOST_HYPHENS comments with two hyphens in them\n";
}

=head2 hyphens(\@lines, $line, $column)

Where in line C<$line> of C<@lines>, counted from 0, the two hyphens are that
libxml2 reports at C<$column>, counted from 1: the first two at or after that
column that neither start C<< <!-- >> nor end with C<< --> >>.  Undef when there
are none, so that the error goes to the caller as it was.

    my $offset = hyphens(\@lines, $line, $column);

Returns an Int, or nothing.

=cut

sub hyphens {
    my ( $lines, $line, $column ) = @_;
    return if $line < 0 || $line > $#$lines;

    my $text = $lines->[$line];
    my $at   = index( $text, '--', ( $column // 1 ) > 2 ? $column - 2 : 0 );
    while ( $at >= 0 ) {
        my $opens  = $at >= 2 && substr( $text, $at - 2, 2 ) eq '<!';
        my $closes = substr( $text, $at + 2, 1 ) eq '>';
        return $at unless $opens || $closes;
        $at = index( $text, '--', $at + 1 );
    }
    return;
}

=head2 children($node)

The child elements of C<$node>, as C<elements> gives them.  Dies on text
beside them that is not space.

    my @elements = children($node);

Returns a list of hashrefs.

=cut

sub children {
    my ($node) = @_;

    my @elements;
    foreach my $child ( $node->childNodes ) {
        my $type = $child->nodeType;
        if ( $type == XML::LibXML::XML_TEXT_NODE() || $type == XML::LibXML::XML_CDATA_SECTION_NODE() ) {
            die "Text outside of an element: '" . substr( $child->data =~ s/\A\s+//sxr, 0, 40 ) . "'\n" if $child->data =~ m/\S/sx;
            next;
        }
        next unless $type == XML::LibXML::XML_ELEMENT_NODE();

        my $element = tidy( $child->cloneNode(1) );
        push @elements, {
            name  => $element->nodeName,
            node  => $element,
            text  => $element->toString(0),
            empty => !$element->hasChildNodes && !$element->hasAttributes,
        };
    }
    return @elements;
}

=head2 tidy($node)

C<$node> with its comments, processing instructions and text that is only
space taken out, at every depth.  The space between tags is for people, and two
blocks that differ in it are the same block.

    my $node = tidy($node);

Returns an XML::LibXML::Node object, the C<$node>.

=cut

sub tidy {
    my ($node) = @_;

    # A queue rather than a call of itself for each child, so that the depth
    # of the XML is not the depth of the stack.
    my @pending = ($node);
    while ( my $current = shift @pending ) {
        foreach my $child ( $current->childNodes ) {
            my $type = $child->nodeType;
            if ( $type == XML::LibXML::XML_COMMENT_NODE() || $type == XML::LibXML::XML_PI_NODE() || ( $type == XML::LibXML::XML_TEXT_NODE() && $child->data !~ m/\S/sx ) ) {
                $current->removeChild($child);
                next;
            }
            push @pending, $child if $type == XML::LibXML::XML_ELEMENT_NODE();
        }
    }
    return $node;
}

=head1 SEE ALSO

L<Configd::Language>

=cut

1;
