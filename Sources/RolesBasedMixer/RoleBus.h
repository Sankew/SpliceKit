// The mixer calls Final Cut selectors that return large structs using the
// arm64 calling convention. Only the Apple silicon slice installs its hooks.
#if defined(__arm64__)
#import <AppKit/AppKit.h>

// Called on the main thread after Final Cut's frameworks have loaded.
BOOL SpliceKit_installRolesBasedMixer(NSMenu *menu);
extern NSToolbarItemIdentifier const SpliceKitRolesBasedMixerToolbarID;
NSToolbarItem *SpliceKit_rolesBasedMixerToolbarItem(void);
void SpliceKit_updateRolesBasedMixerToolbar(NSToolbar *toolbar, NSToolbarItemIdentifier afterItem);
#endif
