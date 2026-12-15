#import "LocalInventory.h"
#import <objc/message.h>

static id Value(id object, NSString *name) {
    SEL selector = NSSelectorFromString(name);
    if (![object respondsToSelector:selector]) return nil;
    return ((id (*)(id, SEL))objc_msgSend)(object, selector);
}

static NSString *StringValue(id object, NSString *name) {
    id value = Value(object, name);
    return [value isKindOfClass:NSString.class] && [value length] ? value : nil;
}

NSArray<NSDictionary<NSString *, NSString *> *> *PKLocalApplications(void) {
    @try {
        id workspace = Value(NSClassFromString(@"LSApplicationWorkspace"), @"defaultWorkspace");
        NSArray *proxies = Value(workspace, @"allInstalledApplications");
        SEL installed = NSSelectorFromString(@"applicationIsInstalled:");
        if (![proxies isKindOfClass:NSArray.class] || ![workspace respondsToSelector:installed]) return nil;
        NSMutableArray *apps = [NSMutableArray array];
        for (id proxy in proxies) {
            NSString *bundle = StringValue(proxy, @"bundleIdentifier");
            NSString *type = StringValue(proxy, @"applicationType");
            if (!bundle || !([type isEqual:@"User"] || [type isEqual:@"System"])) continue;
            if (!((BOOL (*)(id, SEL, id))objc_msgSend)(workspace, installed, bundle)) continue;
            NSString *name = StringValue(proxy, @"localizedName") ?: StringValue(proxy, @"bundleName");
            if (name) [apps addObject:@{@"id": bundle, @"name": name, @"type": type}];
        }
        return apps.count ? apps : nil;
    } @catch (NSException *exception) {
        return nil;
    }
}
