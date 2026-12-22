import {
    _colorRef,
    patchThemeStoreThemeGetter,
    resolveThemeRawColor,
    resolveThemeSemanticColor,
    restoreThemeStoreThemeGetter,
    themeReferences
} from "@lib/addons/themes/colors/updater";
import { NativeThemeModule } from "@lib/api/native/modules";
import { before, instead } from "@lib/api/patcher";
import { findByProps } from "@metro";

const tokenReference = findByProps("SemanticColor");

function baseThemeFor(theme: string): string {
    return themeReferences.get(theme) ?? _colorRef.current?.reference ?? _colorRef.lastSetDiscordTheme ?? "darker";
}

export default function patchDefinitionAndResolver() {
    // Any of Endcord's theme keys, not only the latest: Discord can still hold one from before the theme last changed
    const callback = ([theme]: any[]) => typeof theme === "string" && theme.startsWith("bn-theme-")
        ? [baseThemeFor(theme)]
        : void 0;

    const unpatches: (() => unknown)[] = [];
    const patch = (apply: () => (() => unknown) | void) => {
        try {
            const undo = apply();
            if (typeof undo === "function") unpatches.push(undo);
        } catch (e) {
            console.error("[Endcord] Failed to patch Discord's theme colors", e);
        }
    };

    try {
        patchThemeStoreThemeGetter();
    } catch { /* patched again when a theme is applied */ }

    // Discord's dark/light checks compare against ThemeTypes values, and updateTheme dispatches them too: while a theme
    // is applied each value answers with the theme's key, so a screen holding that key still counts as its base theme
    const themeTypesTarget = findByProps("ThemeTypes");
    const themeTypes = themeTypesTarget?.ThemeTypes
        ?? (themeTypesTarget?.ASH && themeTypesTarget?.LIGHT && themeTypesTarget?.DARK && themeTypesTarget?.ONYX ? themeTypesTarget : null);
    if (themeTypes && typeof themeTypes === "object") {
        const descriptors = new Map<string, PropertyDescriptor>();
        for (const [typeKey, value] of Object.entries<string>({ ...themeTypes })) {
            if (typeof value !== "string") continue;
            try {
                const original = Object.getOwnPropertyDescriptor(themeTypes, typeKey);
                if (original) descriptors.set(typeKey, original);
                Object.defineProperty(themeTypes, typeKey, {
                    configurable: true,
                    enumerable: original?.enumerable ?? true,
                    get: () => {
                        const { current } = _colorRef;
                        return current && current.reference === value ? _colorRef.key : value;
                    }
                });
            } catch { /* a non-configurable value keeps Discord's own */ }
        }
        if (descriptors.size) unpatches.push(() => {
            descriptors.forEach((descriptor, key) => {
                try {
                    Object.defineProperty(themeTypes, key, descriptor);
                } catch { /* already restored */ }
            });
        });
    }

    const rawDescriptors = new Map<string, PropertyDescriptor>();
    Object.keys(tokenReference.RawColor).forEach(key => {
        try {
            const original = Object.getOwnPropertyDescriptor(tokenReference.RawColor, key);
            if (original) rawDescriptors.set(key, original);
            Object.defineProperty(tokenReference.RawColor, key, {
                configurable: true,
                enumerable: original?.enumerable ?? true,
                get: () => {
                    const theme = _colorRef.current;
                    if (!theme) return _colorRef.origRaw[key];
                    return resolveThemeRawColor(theme, key, _colorRef.origRaw) || _colorRef.origRaw[key];
                }
            });
        } catch { /* a read-only raw color keeps Discord's value */ }
    });

    // Native code receives the base theme name; the color table carries the theme's real colors
    if (NativeThemeModule) patch(() => before("updateTheme", NativeThemeModule, callback));

    const resolverTarget = tokenReference.default?.meta ?? tokenReference.default?.internal;
    if (resolverTarget) {
        patch(() => instead("resolveSemanticColor", resolverTarget, (args: any[], orig: any) => {
            const requested = args[0];
            if (typeof requested !== "string" || !requested.startsWith("bn-theme-")) return orig(...args);

            const reference = baseThemeFor(requested);
            args[0] = reference;

            const theme = _colorRef.current;
            if (!theme) return orig(...args);

            const tokenName = tokenNameFromColor(args[1]);
            if (!tokenName) return orig(...args);

            const stockDef = tokenReference.SemanticColor?.[tokenName]?.[reference]
                ?? tokenReference.SemanticColor?.[tokenName]?.[theme.reference];
            const color = resolveThemeSemanticColor(theme, tokenName, stockDef, _colorRef.origRaw);
            if (color) return color;

            // Fallback to Discord's own color for this theme
            return orig(...args);
        }));
    }

    unpatches.push(() => {
        rawDescriptors.forEach((descriptor, key) => {
            try {
                Object.defineProperty(tokenReference.RawColor, key, descriptor);
            } catch { /* already restored */ }
        });
        restoreThemeStoreThemeGetter();
    });

    return () => unpatches.forEach(p => p());
}

/** The token a color object passed to resolveSemanticColor stands for */
function tokenNameFromColor(colorObj: any): string | undefined {
    if (typeof colorObj === "string") return colorObj;
    if (!colorObj || typeof colorObj !== "object") return undefined;

    const symbols = Object.getOwnPropertySymbols(colorObj);
    for (const symbol of symbols) {
        const value = colorObj[symbol];
        if (typeof value === "string" && tokenReference.SemanticColor?.[value]) return value;
    }
    const first = symbols[0] ? colorObj[symbols[0]] : undefined;
    return typeof first === "string" ? first : undefined;
}
