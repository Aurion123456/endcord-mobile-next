import { callLoaderMethod } from "@lib/api/native/modules";
import { settings } from "@lib/api/settings";
import { getProxyFactory } from "@lib/utils/lazy";
import { findByProps, findByPropsLazy, findByStoreNameLazy } from "@metro";
import chroma from "chroma-js";

import { legacyRawColor, legacySemanticColor } from "./legacy";
import { parseColorManifest } from "./parser";
import { ColorManifest, InternalColorDefinition } from "./types";

const tokenRef = findByProps("SemanticColor");
const origRawColor = { ...tokenRef.RawColor };
const AppearanceManager = findByPropsLazy("updateTheme");
const ThemeStore = findByStoreNameLazy("ThemeStore");
const FormDivider = findByPropsLazy("DIVIDER_COLORS");

let _inc = 1;

interface InternalColorRef {
    key: `bn-theme-${string}`;
    current: InternalColorDefinition | null;
    readonly origRaw: Record<string, string>;
    lastSetDiscordTheme: string;
}

/** @internal */
export const _colorRef: InternalColorRef = {
    current: null,
    key: `bn-theme-${_inc}`,
    origRaw: origRawColor,
    lastSetDiscordTheme: "darker"
};

/** The base theme every key was made for, so screens holding an older key still resolve it */
export const themeReferences = new Map<string, InternalColorDefinition["reference"]>();

/**
 * New semantic tokens that Discord draws, mapped to the older names a theme may define them under. Kept here so the
 * JS resolver and the native color table resolve a theme the same way.
 */
export const SEMANTIC_FALLBACK_MAP: Record<string, string> = {
    "BG_BACKDROP": "BACKGROUND_FLOATING",
    "BG_BASE_PRIMARY": "BACKGROUND_PRIMARY",
    "BG_BASE_SECONDARY": "BACKGROUND_SECONDARY",
    "BG_BASE_TERTIARY": "BACKGROUND_SECONDARY_ALT",
    "BG_MOD_FAINT": "BACKGROUND_MODIFIER_ACCENT",
    "BG_MOD_STRONG": "BACKGROUND_MODIFIER_ACCENT",
    "BG_MOD_SUBTLE": "BACKGROUND_MODIFIER_ACCENT",
    "BG_SURFACE_OVERLAY": "BACKGROUND_FLOATING",
    "BG_SURFACE_OVERLAY_TMP": "BACKGROUND_FLOATING",
    "BG_SURFACE_RAISED": "BACKGROUND_MOBILE_PRIMARY"
};

function withOpacity(value: string, opacity: number | undefined): string {
    if (opacity === undefined || opacity === 1) return value;
    try {
        return chroma(value).alpha(opacity).hex();
    } catch {
        return value;
    }
}

/** The theme's color for a semantic token, following legacy names and the token's raw color, or undefined for stock */
export function resolveThemeSemanticColor(
    theme: InternalColorDefinition,
    name: string,
    colorDef: { raw?: string; opacity?: number; } | undefined,
    origRaw: Record<string, string>
): string | undefined {
    let semanticDef: { value: string; opacity: number; } | undefined = theme.semantic[name];
    if (!semanticDef && theme.spec === 2 && name in SEMANTIC_FALLBACK_MAP) {
        semanticDef = theme.semantic[SEMANTIC_FALLBACK_MAP[name]];
    }
    // A theme for older Discord names this color differently
    semanticDef ??= legacySemanticColor(theme, name, colorDef, origRaw);

    if (semanticDef?.value) return withOpacity(semanticDef.value, semanticDef.opacity);

    const rawKey = colorDef?.raw;
    if (rawKey) {
        const rawValue = theme.raw[rawKey] || legacyRawColor(theme, rawKey, origRaw);
        if (rawValue) return withOpacity(rawValue, colorDef.opacity);
    }
    return undefined;
}

/** A theme's raw color, or the old raw color Discord used for the same role, or undefined for stock */
export function resolveThemeRawColor(theme: InternalColorDefinition, key: string, origRaw: Record<string, string>): string | undefined {
    return theme.raw[key] || legacyRawColor(theme, key, origRaw);
}

export interface NativeThemeColors {
    semantic: Record<string, string>;
    raw: Record<string, string>;
}

/**
 * The resolved colors Discord's native iOS views draw with: every semantic token Discord knows, already following the
 * theme's legacy names and raw references, plus the raw colors the theme changes. An empty table means stock colors.
 */
export function buildNativeThemeColors(theme: InternalColorDefinition | null): NativeThemeColors {
    const semantic: Record<string, string> = {};
    const raw: Record<string, string> = {};
    if (!theme) return { semantic, raw };

    const tokens: Record<string, any> = tokenRef?.SemanticColor ?? {};
    for (const token of Object.keys(tokens)) {
        const alternatives = tokens[token];
        const stock = alternatives?.[theme.reference] ?? alternatives?.darker ?? alternatives?.light;
        const value = resolveThemeSemanticColor(theme, token, stock, origRawColor);
        if (value) semantic[token] = value;
    }
    // Colors a theme names that aren't in Discord's current token table, such as KEYBOARD or older token names
    for (const [token, def] of Object.entries(theme.semantic)) {
        if (semantic[token] || !def?.value) continue;
        semantic[token] = withOpacity(def.value, def.opacity);
    }
    if (!semantic.KEYBOARD) {
        const stock = tokens.KEYBOARD?.[theme.reference];
        const value = resolveThemeSemanticColor(theme, "KEYBOARD", stock, origRawColor);
        if (value) semantic.KEYBOARD = value;
    }

    const rawKeys = new Set([...Object.keys(origRawColor), ...Object.keys(theme.raw)]);
    for (const key of rawKeys) {
        const value = resolveThemeRawColor(theme, key, origRawColor);
        if (!value) continue;
        // Only colors the theme changes need to be replaced: everything else keeps Discord's own
        if (value !== origRawColor[key]) raw[key] = value;
    }

    return { semantic, raw };
}

function syncNativeTheme(theme: InternalColorDefinition | null, manifest?: ColorManifest | null) {
    const table = buildNativeThemeColors(theme);
    if (manifest && typeof manifest === "object") {
        try {
            (manifest as any).nativeColors = theme ? table : undefined;
        } catch { /* a frozen manifest just doesn't get the saved table */ }
    }

    // Android's loader has no native color table; only the iOS loader bridge exposes this entry point
    if (typeof (globalThis as any).__ENDCORD_LOADER_CALL__ !== "function") return;
    try {
        callLoaderMethod("endcord.theme.set", theme ? table : { semantic: {}, raw: {} });
    } catch (e) {
        if (!/not implemented|unknown method/i.test(String(e))) {
            console.warn("[Endcord] Couldn't apply native theme colors", e);
        }
    }
}

function unwrapLazy<T>(value: T): T | undefined {
    try {
        const factory = getProxyFactory(value);
        return factory ? factory() : value;
    } catch {
        return undefined;
    }
}

function findOwner(object: any, property: string) {
    for (let proto = object; proto; proto = Object.getPrototypeOf(proto)) {
        if (Object.getOwnPropertyDescriptor(proto, property)) return proto;
    }
    return null;
}

let themeStorePatch: { owner: any; descriptor: PropertyDescriptor; } | null = null;

/**
 * Discord reads ThemeStore.theme to pick which theme's colors to resolve. Its stored value can end up back on the stock
 * theme on iOS (the appearance store initializes before the theme bundle does), so while a theme is applied the getter
 * answers with the theme's own key regardless of what Discord saved.
 */
export function patchThemeStoreThemeGetter() {
    if (themeStorePatch) return;
    try {
        const store: any = unwrapLazy(ThemeStore);
        if (!store) return;
        const owner = findOwner(store, "theme");
        const descriptor = owner && Object.getOwnPropertyDescriptor(owner, "theme");
        if (!owner || !descriptor?.get) return;
        const read = descriptor.get;
        Object.defineProperty(owner, "theme", {
            configurable: true,
            enumerable: descriptor.enumerable,
            get() {
                return _colorRef.current ? _colorRef.key : read.call(unwrapLazy(this) ?? this);
            }
        });
        themeStorePatch = { owner, descriptor };
    } catch {
        // ThemeStore isn't loaded yet; updateBunnyColor runs again on every apply
    }
}

/** @internal */
export function restoreThemeStoreThemeGetter() {
    if (!themeStorePatch) return;
    try {
        Object.defineProperty(themeStorePatch.owner, "theme", themeStorePatch.descriptor);
    } catch { /* owner went away */ }
    themeStorePatch = null;
}

/** Tells Discord's stores and views to resolve colors again after the theme changed */
function refreshDiscordTheme() {
    try {
        (unwrapLazy(ThemeStore) as any)?.emitChange?.();
    } catch { /* not loaded */ }
    try {
        (findByProps("_interceptors", "dispatch") as any)?.dispatch?.({ type: "REFRESH_THEME" });
    } catch { /* not loaded */ }
}

export function updateBunnyColor(colorManifest: ColorManifest | null, { update = true }) {
    if (settings.safeMode?.enabled === true) return;

    patchThemeStoreThemeGetter();

    const internalDef = colorManifest ? parseColorManifest(colorManifest) : null;

    let currentDiscordTheme: string | undefined;
    try {
        currentDiscordTheme = (ThemeStore as any)?.theme;
    } catch { /* not loaded yet */ }

    const ref = Object.assign(_colorRef, {
        current: internalDef,
        key: `bn-theme-${++_inc}`,
        lastSetDiscordTheme: typeof currentDiscordTheme === "string" && !currentDiscordTheme.startsWith("bn-theme-")
            ? currentDiscordTheme
            : _colorRef.lastSetDiscordTheme
    });
    if (internalDef) themeReferences.set(ref.key, internalDef.reference);

    if (internalDef != null) {
        tokenRef.Theme[ref.key.toUpperCase()] = ref.key;
        try { FormDivider.DIVIDER_COLORS[ref.key] = FormDivider.DIVIDER_COLORS[ref.current!.reference]; } catch { /* not loaded */ }

        Object.keys(tokenRef.Shadow ?? {}).forEach(k => tokenRef.Shadow[k][ref.key] = tokenRef.Shadow[k][ref.current!.reference]);
        Object.keys(tokenRef.SemanticColor).forEach(k => {
            tokenRef.SemanticColor[k][ref.key] = {
                ...tokenRef.SemanticColor[k][ref.current!.reference]
            };
        });
    }

    // Saved into the theme manifest so the next start's native colors apply before any JS runs
    syncNativeTheme(internalDef, colorManifest);

    if (update) {
        try {
            AppearanceManager.setShouldSyncAppearanceSettings(false);
        } catch { /* older/newer Discord */ }
        try {
            AppearanceManager.updateTheme(internalDef != null ? ref.key : ref.lastSetDiscordTheme);
        } catch (e) {
            console.error("[Endcord] Couldn't update Discord's theme", e);
        }
    }
    refreshDiscordTheme();
}
