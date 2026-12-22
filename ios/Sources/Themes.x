#import "Themes.h"

#import <UIKit/UIKit.h>
#import <objc/runtime.h>

// The current theme's colors, read on any thread while Discord draws. A theme applied again (after a reload or while
// Discord is running) replaces them, and the ones it replaces are kept alive, so a thread that read the old dictionary
// can still use it.
static NSDictionary *gSemanticColors = nil; // token / selector name -> @{ @"dark": UIColor|NSNull, @"light": UIColor|NSNull }
static NSDictionary *gRawColors      = nil; // raw color name -> UIColor
static NSMutableArray *gReplacedColors = nil;
static NSMutableSet *loggedColors    = nil;
static NSMutableSet *gSwizzledThemeGetters = nil;
static NSMutableSet *gSwizzledRawGetters   = nil;

static void ensureThemeState(void) {
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        gReplacedColors        = [NSMutableArray new];
        loggedColors           = [NSMutableSet new];
        gSwizzledThemeGetters  = [NSMutableSet new];
        gSwizzledRawGetters    = [NSMutableSet new];
    });
}

static NSDictionary *semanticSnapshot(void) {
    @synchronized([UIColor class]) {
        return gSemanticColors ?: @{};
    }
}

static NSDictionary *rawSnapshot(void) {
    @synchronized([UIColor class]) {
        return gRawColors ?: @{};
    }
}

// BACKGROUND_BASE_LOW from backgroundBaseLow; BRAND_500 from brand500; BLUE_NEW_500 from blueNew500
static NSString *camelToSnakeCase(NSString *input) {
    NSMutableString *output = [NSMutableString string];

    for (NSUInteger i = 0; i < input.length; i++) {
        unichar c    = [input characterAtIndex:i];
        unichar prev = i > 0 ? [input characterAtIndex:i - 1] : 0;
        BOOL prevUpper = prev >= 'A' && prev <= 'Z';
        BOOL prevLower = prev >= 'a' && prev <= 'z';
        BOOL prevDigit = prev >= '0' && prev <= '9';
        BOOL cUpper    = c >= 'A' && c <= 'Z';
        BOOL cDigit    = c >= '0' && c <= '9';
        BOOL nextLower = i + 1 < input.length && [input characterAtIndex:i + 1] >= 'a' && [input characterAtIndex:i + 1] <= 'z';

        if (i > 0) {
            if ((cUpper && (prevLower || prevDigit)) || (cUpper && prevUpper && nextLower))
                [output appendString:@"_"];
            else if (cDigit && !prevDigit && (prevLower || prevUpper))
                [output appendString:@"_"];
        }
        [output appendString:[[NSString stringWithCharacters:&c length:1] uppercaseString]];
    }
    return output;
}

/**
 * Discord's current semantic names -> the older ones a theme may define them under, both ways: an old Discord build
 * asking for BACKGROUND_PRIMARY finds a theme's color for BACKGROUND_BASE_LOW, and the other way around.
 */
static NSDictionary<NSString *, NSArray<NSString *> *> *semanticAliases(void) {
    static NSDictionary *aliases;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        NSDictionary *newToOld = @{
            @"BACKGROUND_BASE_LOW": @[ @"BACKGROUND_PRIMARY", @"CHAT_BACKGROUND", @"BG_BASE_PRIMARY" ],
            @"BACKGROUND_BASE_LOWER": @[ @"BACKGROUND_SECONDARY", @"BACKGROUND_MOBILE_PRIMARY", @"BG_BASE_SECONDARY" ],
            @"BACKGROUND_BASE_LOWEST": @[ @"BACKGROUND_TERTIARY", @"BACKGROUND_MOBILE_SECONDARY", @"BG_BASE_TERTIARY" ],
            @"BACKGROUND_SURFACE_HIGH": @[ @"BACKGROUND_FLOATING", @"BACKGROUND_SECONDARY_ALT" ],
            @"BACKGROUND_SURFACE_HIGHEST": @[ @"BACKGROUND_NESTED_FLOATING", @"BACKGROUND_FLOATING" ],
            @"BG_SURFACE_RAISED": @[ @"BACKGROUND_MOBILE_PRIMARY", @"BACKGROUND_SECONDARY" ],
            @"BACKGROUND_MOD_SUBTLE": @[ @"BACKGROUND_MODIFIER_HOVER" ],
            @"BACKGROUND_MOD_NORMAL": @[ @"BACKGROUND_MODIFIER_ACTIVE" ],
            @"BACKGROUND_MOD_STRONG": @[ @"BACKGROUND_MODIFIER_SELECTED" ],
            @"BACKGROUND_MOD_MUTED": @[ @"BACKGROUND_MODIFIER_ACCENT" ],
            @"TEXT_DEFAULT": @[ @"TEXT_NORMAL" ],
            @"TEXT_STRONG": @[ @"HEADER_PRIMARY", @"TEXT_NORMAL" ],
            @"TEXT_SUBTLE": @[ @"HEADER_SECONDARY", @"TEXT_MUTED" ],
            @"ICON_DEFAULT": @[ @"INTERACTIVE_NORMAL" ],
            @"ICON_STRONG": @[ @"INTERACTIVE_ACTIVE" ],
            @"ICON_MUTED": @[ @"INTERACTIVE_MUTED" ],
            @"ICON_SUBTLE": @[ @"INTERACTIVE_MUTED" ],
            @"INTERACTIVE_TEXT_DEFAULT": @[ @"INTERACTIVE_NORMAL" ],
            @"INTERACTIVE_TEXT_HOVER": @[ @"INTERACTIVE_HOVER" ],
            @"INTERACTIVE_TEXT_ACTIVE": @[ @"INTERACTIVE_ACTIVE" ],
            @"INTERACTIVE_ICON_DEFAULT": @[ @"INTERACTIVE_NORMAL" ],
            @"INTERACTIVE_ICON_HOVER": @[ @"INTERACTIVE_HOVER" ],
            @"INTERACTIVE_ICON_ACTIVE": @[ @"INTERACTIVE_ACTIVE" ],
            @"INPUT_BACKGROUND_DEFAULT": @[ @"INPUT_BACKGROUND" ],
            @"CHAT_INPUT_BACKGROUND": @[ @"REDESIGN_CHAT_INPUT_BACKGROUND", @"INPUT_BACKGROUND" ],
            @"MOBILE_CHATINPUT_BACKGROUND_DEFAULT": @[ @"REDESIGN_CHAT_INPUT_BACKGROUND", @"INPUT_BACKGROUND" ],
            @"MESSAGE_MENTIONED_BACKGROUND_DEFAULT": @[ @"BACKGROUND_MENTIONED" ],
            @"MESSAGE_MENTIONED_BACKGROUND_HOVER": @[ @"BACKGROUND_MENTIONED_HOVER" ],
            @"MOBILE_ANDROID_BUTTON_BACKGROUND_RIPPLE": @[ @"ANDROID_RIPPLE" ],
            @"CARD_BACKGROUND_DEFAULT": @[ @"CARD_PRIMARY_BG", @"BACKGROUND_SECONDARY" ],
            @"CARD_SECONDARY_BACKGROUND_DEFAULT": @[ @"CARD_SECONDARY_BG" ],
        };

        NSMutableDictionary *lookup = [NSMutableDictionary dictionary];
        [newToOld enumerateKeysAndObjectsUsingBlock:^(NSString *key, NSArray *olds, BOOL *stop) {
            lookup[key] = olds;
            for (NSString *old in olds) {
                NSMutableArray *list = [lookup[old] mutableCopy] ?: [NSMutableArray array];
                if (![list containsObject:key])
                    [list addObject:key];
                lookup[old] = [list copy];
            }
        }];
        aliases = [lookup copy];
    });
    return aliases;
}

static UIColor *colorValue(id value) {
    if ([value isKindOfClass:[UIColor class]])
        return value;
    return hexToUIColor(value);
}

/**
 * One semantic color, either a resolved color (the same for dark and light) or the older [dark, light] pair themes use,
 * where false or a missing entry leaves Discord's own color for that side.
 */
static NSDictionary *normalizeSemanticEntry(id value) {
    UIColor *dark  = nil;
    UIColor *light = nil;

    if ([value isKindOfClass:[NSString class]]) {
        dark = light = colorValue(value);
    } else if ([value isKindOfClass:[NSArray class]]) {
        NSArray *colors = value;
        if (colors.count > 0)
            dark = colorValue(colors[0]);
        if (colors.count > 1)
            light = colorValue(colors[1]);
    } else if ([value isKindOfClass:[NSDictionary class]]) {
        dark  = colorValue(value[@"dark"]);
        light = colorValue(value[@"light"]);
    }

    if (!dark && !light)
        return nil;
    return @{
        @"dark": dark ?: [NSNull null],
        @"light": light ?: [NSNull null]
    };
}

static NSDictionary *normalizeSemanticDictionary(NSDictionary *source) {
    if (![source isKindOfClass:[NSDictionary class]])
        return @{};
    NSMutableDictionary *result = [NSMutableDictionary dictionaryWithCapacity:source.count];
    [source enumerateKeysAndObjectsUsingBlock:^(id key, id value, BOOL *stop) {
        if (![key isKindOfClass:[NSString class]])
            return;
        NSDictionary *entry = normalizeSemanticEntry(value);
        if (entry)
            result[key] = entry;
    }];
    return [result copy];
}

static NSDictionary *normalizeRawDictionary(NSDictionary *source) {
    if (![source isKindOfClass:[NSDictionary class]])
        return @{};
    NSMutableDictionary *result = [NSMutableDictionary dictionaryWithCapacity:source.count];
    [source enumerateKeysAndObjectsUsingBlock:^(id key, id value, BOOL *stop) {
        if (![key isKindOfClass:[NSString class]])
            return;
        UIColor *color = colorValue(value);
        if (color)
            result[key] = color;
    }];
    return [result copy];
}

static BOOL currentDiscordThemeIsLight(void) {
    // Discord's own theme index on builds that have it: 0 is dark, 1 is light
    Class themeClass = objc_getClass("DCDTheme");
    SEL indexSelector = NSSelectorFromString(@"themeIndex");
    if (themeClass && class_getClassMethod(themeClass, indexSelector)) {
        NSInteger index = ((NSInteger (*)(id, SEL))objc_msgSend)(themeClass, indexSelector);
        if (index == 0)
            return NO;
        if (index == 1)
            return YES;
    }

    UITraitCollection *traits = nil;
    if (@available(iOS 13.0, *))
        traits = [UITraitCollection currentTraitCollection];
    if (!traits || traits.userInterfaceStyle == UIUserInterfaceStyleUnspecified)
        traits = [UIScreen mainScreen].traitCollection;
    return traits.userInterfaceStyle == UIUserInterfaceStyleLight;
}

static UIColor *colorFromEntry(id entry) {
    if (![entry isKindOfClass:[NSDictionary class]])
        return nil;
    id selected = currentDiscordThemeIsLight() ? entry[@"light"] : entry[@"dark"];
    return [selected isKindOfClass:[UIColor class]] ? selected : nil;
}

/** Finds an entry by selector/token name, trying the snake case form and the known old names too */
static id semanticEntryForName(NSDictionary *semantic, NSString *name) {
    if (!semantic.count || !name.length)
        return nil;

    NSString *snake   = camelToSnakeCase(name);
    NSString *upper   = name.uppercaseString;
    NSString *upperSnake = snake.uppercaseString;
    NSArray *candidates = @[ name, snake, upper, upperSnake ];
    for (NSString *candidate in candidates) {
        id entry = semantic[candidate];
        if (entry)
            return entry;
    }

    NSDictionary *aliases = semanticAliases();
    NSArray *linked = aliases[upperSnake] ?: aliases[upper] ?: aliases[name];
    for (NSString *alias in linked) {
        id entry = semantic[alias] ?: semantic[alias.uppercaseString];
        if (entry)
            return entry;
        NSString *aliasSnake = camelToSnakeCase(alias);
        entry = semantic[aliasSnake] ?: semantic[aliasSnake.uppercaseString];
        if (entry)
            return entry;
    }
    return nil;
}

static UIColor *semanticColorNamed(NSString *name) {
    NSDictionary *semantic = semanticSnapshot();
    return colorFromEntry(semanticEntryForName(semantic, name));
}

static void logColorOnce(NSString *name, NSString *kind) {
    if (!loggedColors)
        return;
    @synchronized(loggedColors) {
        if ([loggedColors containsObject:name])
            return;
        [loggedColors addObject:name];
    }
    BunnyLog(@"Applied %@ color: %@", kind, name);
}

/**
 * Whether a theme's raw color can be one of UIColor's class methods: only a name that can't be any other method
 * (+alloc, +new, a method with arguments), and only one UIColor has itself, not one it inherits from NSObject, that
 * takes nothing and returns an object. A theme is data from anyone; it mustn't be able to break Discord.
 */
static BOOL canReplaceRawColor(NSString *key, Method *existing) {
    static NSRegularExpression *pattern;
    static dispatch_once_t onceToken;
    dispatch_once(&onceToken, ^{
        pattern = [NSRegularExpression regularExpressionWithPattern:@"^[A-Z][A-Z0-9_]*$" options:0 error:nil];
    });
    if (![key isKindOfClass:[NSString class]] ||
        [pattern numberOfMatchesInString:key options:0 range:NSMakeRange(0, key.length)] == 0)
        return NO;

    *existing = NULL;
    Class metaClass       = object_getClass([UIColor class]);
    SEL selector          = NSSelectorFromString(key);
    unsigned int count    = 0;
    Method *methods       = class_copyMethodList(metaClass, &count);
    for (unsigned int i = 0; i < count; i++) {
        if (method_getName(methods[i]) == selector) {
            *existing = methods[i];
            break;
        }
    }
    free(methods);

    if (!*existing)
        return !class_getClassMethod([UIColor class], selector);

    char returnType[8];
    method_getReturnType(*existing, returnType, sizeof(returnType));
    return method_getNumberOfArguments(*existing) == 2 && returnType[0] == '@';
}

/**
 * Replaces the raw color getters named by the theme. Each replacement reads the current table, so removing a color
 * (or clearing the theme) hands the getter back to Discord's original implementation.
 */
static void swizzleRawColorMethods(NSDictionary *rawColors) {
    ensureThemeState();
    if (!rawColors.count)
        return;

    BunnyLog(@"Processing %lu raw color methods", (unsigned long)rawColors.count);

    @synchronized(gSwizzledRawGetters) {
        for (NSString *key in rawColors) {
            if (![key isKindOfClass:[NSString class]] || [gSwizzledRawGetters containsObject:key])
                continue;

            Method existingMethod = NULL;
            if (!canReplaceRawColor(key, &existingMethod)) {
                BunnyLog(@"Skipping raw color %@: it isn't a color name", key);
                continue;
            }

            SEL selector  = NSSelectorFromString(key);
            IMP original  = existingMethod ? method_getImplementation(existingMethod) : NULL;
            IMP implementation = imp_implementationWithBlock(^UIColor *(id self) {
                UIColor *color = rawSnapshot()[key];
                if (color) {
                    logColorOnce(key, @"raw");
                    return color;
                }
                if (original)
                    return ((UIColor * (*)(id, SEL)) original)(self, selector);
                return [UIColor clearColor];
            });

            if (existingMethod) {
                method_setImplementation(existingMethod, implementation);
            } else {
                class_addMethod(object_getClass([UIColor class]), selector, implementation, "@16@0:8");
            }
            [gSwizzledRawGetters addObject:key];
        }
    }
}

/**
 * Replaces every DCDThemeColor color getter once. The replacement reads the current theme table every time Discord
 * asks for a color, and falls back to Discord's original implementation when the theme has no color for it, so a theme
 * applied after launch works and clearing it restores stock colors.
 */
static void swizzleDCDThemeColorMethods(void) {
    ensureThemeState();
    Class targetClass = objc_getClass("DCDThemeColor");
    if (!targetClass)
        return;

    @synchronized(gSwizzledThemeGetters) {
        unsigned int methodCount = 0;
        Method *methods          = class_copyMethodList(object_getClass(targetClass), &methodCount);
        if (!methods)
            return;

        for (unsigned int i = 0; i < methodCount; i++) {
            Method method = methods[i];
            char returnType[8];
            method_getReturnType(method, returnType, sizeof(returnType));
            if (returnType[0] != '@' || method_getNumberOfArguments(method) != 2)
                continue;

            SEL selector   = method_getName(method);
            NSString *name = NSStringFromSelector(selector);
            if (!name.length || [gSwizzledThemeGetters containsObject:name])
                continue;

            IMP original   = method_getImplementation(method);
            IMP replacement = imp_implementationWithBlock(^UIColor *(id self) {
                UIColor *color = semanticColorNamed(name);
                if (color) {
                    logColorOnce(name, @"theme");
                    return color;
                }
                return ((UIColor * (*)(id, SEL)) original)(self, selector);
            });

            method_setImplementation(method, replacement);
            [gSwizzledThemeGetters addObject:name];
        }

        free(methods);
    }
}

/** The keyboard's color in the current theme, or nil to leave the keyboard as Discord has it */
static UIColor *keyboardColor(void) {
    UIColor *color = semanticColorNamed(@"KEYBOARD");
    if (!color)
        color = semanticColorNamed(@"BACKGROUND_PRIMARY");
    if (!color)
        color = semanticColorNamed(@"BACKGROUND_BASE_LOW");
    return color;
}

static BOOL isThemeLight(UIColor *color) {
    CGFloat r = 0, g = 0, b = 0;
    if (![color getRed:&r green:&g blue:&b alpha:NULL])
        return NO;
    CGFloat luminance = 0.2126 * r + 0.7152 * g + 0.0722 * b;
    return luminance > 0.70;
}

@interface UIKeyboard : UIView
@end

@interface UIKeyboardDockView : UIView
@end

@interface TUIPredictionView : UIView
@end

@interface TUIEmojiSearchInputView : UIView
@end

@interface UIKBRenderConfig : NSObject
-(void)setLightKeyboard:(BOOL)light;
+(void)refreshKeyboard;
+(id)darkConfig;
+(id)defaultConfig;
+(id)defaultEmojiConfig;
+(id)lowQualityDarkConfig;
@end

// Without a theme with colors for it, the keyboard is left alone
%group KEYBOARD

	%hook UIKeyboard
	- (void)didMoveToWindow {
		%orig;

		UIColor *color = keyboardColor();
		if (color) {
			[%c(UIKBRenderConfig) refreshKeyboard];
			[self setBackgroundColor:color];
		}
	}

	%end

	%hook UIKeyboardDockView

	- (void)didMoveToWindow {
		%orig;

		UIColor *color = keyboardColor();
		if (color)
			[self setBackgroundColor:color];
	}

	%end

	%hook UIKBRenderConfig

	- (void)setLightKeyboard:(BOOL)arg1 {
		UIColor *color = keyboardColor();
		%orig(color ? isThemeLight(color) : arg1);
	}

	%new
	+(void)refreshKeyboard {
		[[self darkConfig] setLightKeyboard:TRUE];
		[[self defaultConfig] setLightKeyboard:TRUE];
		[[self defaultEmojiConfig] setLightKeyboard:TRUE];
		[[self lowQualityDarkConfig] setLightKeyboard:TRUE];
	}

	%end

	%hook TUIPredictionView
	- (void)didMoveToWindow {
		%orig;

		UIColor *color = keyboardColor();
		if (color) {
			[self setBackgroundColor:color];
			for (UIView *subview in self.subviews) {
				[subview setBackgroundColor:color];
			}
		}
	}
	%end

	%hook TUIEmojiSearchInputView

	- (void)didMoveToWindow {
		%orig;

		UIColor *color = keyboardColor();
		if (color)
			[self setBackgroundColor:color];
	}

	%end

%end

static void applyThemeColors(NSDictionary *semanticColors, NSDictionary *rawColors) {
    ensureThemeState();
    NSDictionary *semantic = [semanticColors copy] ?: @{};
    NSDictionary *raw      = [rawColors copy] ?: @{};

    @synchronized([UIColor class]) {
        if (gSemanticColors)
            [gReplacedColors addObject:gSemanticColors];
        if (gRawColors)
            [gReplacedColors addObject:gRawColors];
        gSemanticColors = semantic;
        gRawColors      = raw;
    }

    // Replaces methods once, and keeps doing so until every getter is covered; also retries if DCDThemeColor wasn't
    // loaded yet when the theme was first applied
    swizzleDCDThemeColorMethods();
    if (raw.count)
        swizzleRawColorMethods(raw);
}

/**
 * Applies a table resolved by the bundle: { semantic: { tokenOrSelector: "#rrggbb" }, raw: { RAW_NAME: "#rrggbb" } }.
 * An empty table or nil clears the theme, returning every getter to Discord's own colors.
 */
void setNativeThemeColors(NSDictionary *nativeColors) {
    NSDictionary *semanticSource = [nativeColors isKindOfClass:[NSDictionary class]] ? nativeColors[@"semantic"] : nil;
    NSDictionary *rawSource      = [nativeColors isKindOfClass:[NSDictionary class]] ? nativeColors[@"raw"] : nil;
    NSDictionary *semantic       = normalizeSemanticDictionary(semanticSource);
    NSDictionary *raw            = normalizeRawDictionary(rawSource);

    if (!nativeColors || (semantic.count == 0 && raw.count == 0)) {
        BunnyLog(@"Clearing theme colors");
        applyThemeColors(@{}, @{});
        return;
    }

    BunnyLog(@"Applying native theme (%lu semantic colors, %lu raw colors)",
             (unsigned long)semantic.count, (unsigned long)raw.count);
    applyThemeColors(semantic, raw);
}

/** The older stored shape: semanticColors holds [dark, light] pairs, rawColors holds hex strings */
void initializeThemeColors(NSDictionary *semanticColors, NSDictionary *rawColors) {
    NSDictionary *semantic = normalizeSemanticDictionary(semanticColors);
    NSDictionary *raw      = normalizeRawDictionary(rawColors);
    if (semantic.count == 0 && raw.count == 0)
        return;

    BunnyLog(@"Initializing theme (%lu semantic colors, %lu raw colors)",
             (unsigned long)semantic.count, (unsigned long)raw.count);
    applyThemeColors(semantic, raw);
}

%ctor {
    if (isAppExtension()) return;

    ensureThemeState();
    // Swizzle as soon as Discord's classes are here, even before any theme is loaded
    swizzleDCDThemeColorMethods();

    NSBundle* bundle = [NSBundle bundleWithPath:@"/System/Library/PrivateFrameworks/TextInputUI.framework"];
	if (!bundle.loaded) [bundle load];

	%init(KEYBOARD);

}
