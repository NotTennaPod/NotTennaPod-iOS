#!/bin/zsh
# The view tests and the UI journeys, on the test Simulators (Tools/simulators.sh makes them).
#   Tools/test-simulators.sh views [Suite[/test]...]       these on one iPhone; with no name every test over three iPhones,
#                                                          and what can differ there on the iPad and the Duo
#   Tools/test-simulators.sh journeys [Class[/test]...]    each once, spread over the four iPhones
# Results: .work/simulators/<views|journeys>/<device or lane>.xcresult and .log. NTP_RUNNER, on a shared Mac, names the runner
# that lends the processors and Simulators.
set -euo pipefail
script=${0:A}
cd ${script:h:h}
phones=("NTP iPhone 1" "NTP iPhone 2" "NTP iPhone 3" "NTP iPhone 4")
# The suites a wide or folding window, a split drawer or the other idiom can break: they also run on the iPad and the Duo.
layout=(AddPodcastViewTests AllEpisodesFilterViewTests DownloadsScreenViewTests EpisodeDetailsMenuViewTests
  EpisodeDetailsReachabilityTests EpisodePagerViewTests HomeSectionsViewTests InterfaceSettingsViewTests
  KeepLogoutViewTests KeepSkippedEpisodesPreferenceViewTests LibraryReloadViewTests NavigationRowViewTests
  PlaybackVideoControllerTests PlaybackVideoPresentationTests PlaybackVideoSurfaceTests PlayerShareViewTests
  PlayerShellAnimationViewTests PresentationResizingViewTests QueueInteractionViewTests SceneRestorationViewTests
  ServerSynchronizationSettingsViewTests SettingsRootViewTests SettingsSearchViewTests ShellResizingViewTests
  SleepTimerViewTests StatisticsTabsViewTests SubscriptionsScreenViewTests TranscriptViewTests)
# The slowest suites, about a third of the time each: on the second and third iPhone. Every other suite runs on the first.
second=(FeedInformationFlowTests IncrementalScreenViewTests InterfaceSettingsViewTests ListInboxActionViewTests
  OtherScreensIncrementalViewTests PreviewWiringTests ShownotesSubresourceTests SwipeSettingsViewTests)
third=(ApplicationPlaybackSourceTests ArtworkCacheTests BackgroundMediaDownloadsViewTests EpisodeDetailsMenuViewTests
  EpisodePagerViewTests InterruptedWorkNoticeViewTests LargeLibraryViewTests LocalEpisodeRowPlaybackViewTests
  PlaybackVideoPresentationTests PlayerChaptersTests PlayerWidgetViewTests SceneRestorationViewTests
  SettingsSearchViewTests ShellResizingViewTests ShownotesLifetimeViewTests ShownotesRecoveryViewTests
  SubscriptionTagsViewTests)
kind=${1:-}
[[ $kind == (views|journeys) ]] || { sed -n '2,7p' $script >&2; exit 2 }
shift

if [[ -n ${NTP_RUNNER:-} ]]; then
  if [[ $kind == views ]]; then
    needs=(--cpu 4 --limit 900 --sim "$phones[1]")
    (( $# )) || needs+=(--sim "$phones[2]" --sim "$phones[3]" --sim "NTP iPad" --sim "NTP Duo")
  else
    needs=(--cpu 4 --limit 1200 --journeys)
    for phone in $phones; do needs+=(--sim "$phone"); done
  fi
  exec python3 $NTP_RUNNER ios-$kind $needs -- env -u NTP_RUNNER $script $kind "$@"
fi

out=.work/simulators/$kind build=.work/simulators/build-$kind
rm -rf $out; mkdir -p $out
scheme=NotTennaPodViewTests target=NotTennaPodViewTests
[[ $kind == views ]] || { scheme=NotTennaPod target=NotTennaPodUITests }
# The Simulators boot while the build runs and stay on: xcodebuild would boot each for its tests and shut it down again.
devices=($phones); [[ $kind == journeys ]] || devices=("$phones[1]" "$phones[2]" "$phones[3]" "NTP iPad" "NTP Duo")
[[ $kind == journeys ]] || (( ! $# )) || devices=("$phones[1]")
for device in $devices; do xcrun simctl bootstatus "$device" -b > /dev/null 2>&1 & done
test_options=(-collect-test-diagnostics never -parallel-testing-enabled NO -test-timeouts-enabled YES -maximum-test-execution-time-allowance 300)
xcodebuild build-for-testing -quiet -jobs 6 -project NotTennaPod.xcodeproj -scheme $scheme -derivedDataPath $build \
  COMPILER_INDEX_STORE_ENABLE=NO GCC_GENERATE_DEBUGGING_SYMBOLS=NO \
  -destination "platform=iOS Simulator,name=$phones[1]" > $out/build.log 2>&1 || { grep -E 'error:' $out/build.log | sort -u; exit 1 }

# run NAME DEVICE BUILD [SELECTOR...]: a selector starting with - leaves a suite out.
run() {
  local name=$1 device=$2 products=$3; shift 3
  xcrun simctl bootstatus "$device" -b > /dev/null
  xcodebuild test-without-building -project NotTennaPod.xcodeproj -scheme $scheme -derivedDataPath $products \
    -destination "platform=iOS Simulator,name=$device" $test_options -resultBundlePath $out/$name.xcresult \
    ${${@/#/-only-testing:$target/}/#-only-testing:$target\/-/-skip-testing:$target/} > $out/$name.log 2>&1
}
pids=() names=()
if [[ $kind == views ]]; then
  Tools/shownotes-tls-fixture.sh > $out/tls.log 2>&1
  if (( $# )); then
    names=(iphone); run iphone "$phones[1]" $build "$@" & pids=($!)
  else
    names=(iphone-1 iphone-2 iphone-3 ipad duo)
    run iphone-1 "$phones[1]" $build ${${(@)second}/#/-} ${${(@)third}/#/-} & pids=($!)
    run iphone-2 "$phones[2]" $build $second & pids+=($!)
    run iphone-3 "$phones[3]" $build $third & pids+=($!)
    run ipad "NTP iPad" $build $layout & pids+=($!)
    run duo "NTP Duo" $build $layout & pids+=($!)
  fi
else
  # Every lane runs the pinned server; build it once, before one starts it.
  Tools/ntp-server.sh --with-web > $out/server.log 2>&1 || { tail -5 $out/server.log; exit 1 }
  lanes=("${(@f)$(python3 Tools/journey-lanes.py $#phones "$@")}")
  Tools/test-fixtures.py start "${(@)phones[1,$#lanes]}" > $out/fixtures.log 2>&1 || { tail -5 $out/fixtures.log; exit 1 }
  trap 'Tools/test-fixtures.py stop' EXIT
  for (( lane = 1; lane <= $#lanes; lane++ )); do
    # Each lane has its own copy of the products, whose test configuration xcodebuild rewrites.
    rm -rf $build-$lane; cp -cR $build $build-$lane
    names+=($lane)
    TEST_RUNNER_NTP_PORTS="$(<.work/test-fixtures/lane-$lane/ports.json)" run $lane "$phones[$lane]" $build-$lane ${=lanes[$lane]} & pids+=($!)
  done
fi
failed=0
for (( i = 1; i <= $#pids; i++ )); do
  wait $pids[$i] || failed=1
  python3 Tools/simulator-results.py $names[$i] $out/$names[$i].xcresult || { failed=1; tail -5 $out/$names[$i].log }
done
exit $failed
