#!/bin/bash
set -euo pipefail
cd "$(dirname "$0")/.."
./scripts/check-no-network.sh

# Scope the existing real-time UI exceptions to one call per function. These
# tests wait for animations, thumbnail races, stale callbacks and run-loop work.
# shellcheck disable=SC2016  # The variables below belong to Perl.
find Sources Tests -type f -name '*.swift' -print0 | xargs -0 perl -e '
    my %timing = (
        "Support.eventually" => 2,
        "SnapshotTests.settle" => 450,
        "SnapshotTests.write" => 400,
        "ScrubEngineTests.engine" => "thumbnailDelay",
        "ScrubEngineTests.aCachedPreviewNeverFlashesTheDimmedThumbnail" => 80,
        "ScrubEngineTests.aNewerRequestSilencesTheOlderOne" => 40,
        "ScrubEngineTests.prefetchFollowsTheScrubDirectionAndIsNotRepeated" => 30,
        "ViewModelTests.aSlowOlderSearchCannotReplaceANewerOne" => 30,
        "ViewModelTests.aSearchAnswerCannotMoveAViewerTheUserScrubbedSince" => 30,
        "ViewModelTests.aStaleDecodeCannotReplaceANewerSelection" => 60,
        "ViewModelTests.aQueuedWindowReadCannotUndoANewerStep" => 30,
        "ViewModelTests.jumpToSurroundingTimelineKeepsTheMomentAndClearsTheQuery" => 30,
    );
    for my $file (@ARGV) {
        open my $fh, "<", $file or die "$file: $!";
        my $previous = "";
        my $function = "";
        while (<$fh>) {
            my $where = "$file:$.";
            if ($file =~ m{^Sources/} && (/\@unchecked\s+Sendable/ || /nonisolated\s*\(\s*unsafe\s*\)/)) {
                die "$where missing adjacent SAFETY explanation\n"
                    unless $previous =~ m{^\s*// SAFETY:\s*\S} || m{// SAFETY:\s*\S};
            }
            if ($file !~ m{^Sources/RecalldCore/} && (/\bMATCH\b/ || /\bmatch\s+(?:\?|:|\x27|"|\\\()/i)) {
                die "$where raw SQL MATCH outside RecalldCore\n";
            }
            $function = $1 if /\bfunc\s+(\w+)/;
            if ($file =~ m{^Tests/} && /\bTask\s*\.\s*sleep\b/) {
                my ($suite) = $file =~ m{^Tests/RecalldUITests/(\w+)\.swift$};
                my $delay = delete $timing{"$suite.$function"};
                my $arg = $delay eq "thumbnailDelay" ? $delay : ".milliseconds($delay)";
                die "$where unexpected Task.sleep\n" unless defined $delay
                    && s/Task\.sleep\(for: \Q$arg\E\)// && !/\bTask\s*\.\s*sleep\b/;
            }
            $previous = $_;
        }
        close $fh or die "$file: $!";
    }
'
./scripts/schema.sh --check
