package Weather4Lox::MqttTopics;

# All values are sent to the MQTT broker as retained messages, so they stay there until they are deleted.
# datatoloxone.pl remembers its topics in a file. If the user changes the top-level topic, the structure of the
# topics or the selected forecast periods, the topics that are no longer used can be deleted (issue #119).

use strict;
use warnings;
use Exporter 'import';

our @EXPORT_OK = qw(update_topics);

# Compare the topics of the previous runs with the topics of this run.
# Parameter:
#   state:     { topic => "w4l", separator => "/", topics => [...] } of the previous run, {} if there was none
#   topic:     top-level topic
#   separator: "/" for structured topics, otherwise "_"
#   published: topics that were sent in this run, including the ones without a value
#   selected:  selected periods, e.g. { dfc => { 0 => 1 }, hfc => {}, nxh => { 4 => 1 } }
# Returns the topics to delete, the new state and whether the state has changed.
#
# A topic that was not sent in this run is only deleted because of a changed setting. It is kept if just the
# data is missing, e.g. because a weather service does not answer.
sub update_topics {
    my ($state, $topic, $separator, $published, $selected) = @_;
    my @previous = ref($state->{topics}) eq 'ARRAY' ? grep { defined && !ref && length } @{ $state->{topics} } : ();
    my %published = map { $_ => 1 } @$published;
    my $sameNames = ($state->{topic} // '') eq $topic && ($state->{separator} // '') eq $separator;

    my (@obsolete, @kept);
    for my $name (grep { !$published{$_} } @previous) {
        my $unused = !$sameNames;
        if (!$unused && $name =~ m{^\Q$topic\E/([a-z]+)(\d+)\Q$separator\E}) {
            $unused = $selected->{$1} && !$selected->{$1}{$2};
        }
        if ($unused) {
            push @obsolete, $name;
        } else {
            push @kept, $name;
        }
    }

    my @topics = sort(keys %published, @kept);
    my $changed = !$sameNames || join("\n", @topics) ne join("\n", sort @previous);
    return (\@obsolete, { topic => $topic, separator => $separator, topics => \@topics }, $changed);
}

1;
