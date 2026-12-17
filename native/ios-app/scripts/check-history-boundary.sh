set -eu
cd "$1"
if grep -nE 'PKInProcess|InProcessWDA|SRNativeSession|RecoveredNative|XCTRunnerDaemonSession|openWithoutAutomation|openHistoryReader|QuietHistoryReader|TeachingReader|HistoryBoundaryProbe|[.]prepare[(]|(closeInProcess|startSession|warmInProcess|wakeRunner|claimTeachingSession)[(]' ./*.swift; then
    echo 'error: Screen History must not open or control a developer session.' >&2
    exit 1
else
    test "$?" -eq 1
fi
