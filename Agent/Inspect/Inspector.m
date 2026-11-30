#import "Agent.h"

// What `tap` means by a name, for UIKit and AppKit alike. Exactly: the element's label
// or its identifier is the query. Otherwise: its label contains the query. A tap takes
// the first element on screen that matches exactly, and with none, the first that
// matches otherwise.
BOOL SWPElementMatches(id element, NSString *label, NSString *query, BOOL exactly) {
    if (!exactly) return [label containsString:query];
    NSString *identifier = [element respondsToSelector:@selector(accessibilityIdentifier)] ? [element accessibilityIdentifier] : nil;
    return [label isEqualToString:query] || [identifier isEqualToString:query];
}
