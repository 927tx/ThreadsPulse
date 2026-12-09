#import <Foundation/Foundation.h>

// Debug log: what Debug Hints show, kept in a file so testers can send it after the fact.
// Lines are only written while Debug Hints is on (crash reasons always). The file survives relaunches and is trimmed
// to its newest part once it grows past a size cap.

#ifdef __cplusplus
extern "C" {
#endif

// One line: "MM-dd HH:mm:ss.SSS [tag] message". Safe from any thread; does nothing while Debug
// Hints is off.
void TPLogWrite(NSString *tag, NSString *message);

// Writes a separator with the plugin and Threads versions. Called once per launch.
void TPLogMarkLaunch(void);

// Records uncaught exceptions (name, reason, stack) even while Debug Hints is off. Call first in %ctor.
void TPLogInstallCrashHandler(void);

NSUInteger TPLogLineCount(void);
unsigned long long TPLogSize(void);
void TPLogClear(void);

// The file contents, waiting for pending writes first.
NSString *TPLogContents(void);

#ifdef __cplusplus
}
#endif
