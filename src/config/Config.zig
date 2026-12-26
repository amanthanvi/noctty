/// Config is the main config struct. These fields map directly to the
/// CLI flag names hence we use a lot of `@""` syntax to support hyphens.

// Pandoc is used to automatically generate manual pages and other forms of
// documentation, so documentation comments on fields in the Config struct
// should use Pandoc's flavor of Markdown.
//
// For a reference to Pandoc's Markdown see their [online
// manual.](https://pandoc.org/MANUAL.html#pandocs-markdown)

const Config = @This();

/// Windows renderer preference. See the `renderer` setting below.
pub const RendererBackend = enum { opengl, d3d11, @"d3d11-warp" };

const std = @import("std");
const builtin = @import("builtin");
const build_config = @import("../build_config.zig");
const assert = @import("../quirks.zig").inlineAssert;
const Allocator = std.mem.Allocator;
const ArenaAllocator = std.heap.ArenaAllocator;
const global = @import("../global.zig");
const deepEqual = @import("../datastruct/comparison.zig").deepEqual;
const FontCodepointMap = @import("../font/CodepointMap.zig");
const FontMetrics = @import("../font/Metrics.zig");
const FontVariation = @import("../font/variation.zig").Variation;
const inputpkg = @import("../input.zig");
const internal_os = @import("../os/main.zig");
const cli_args = @import("../cli/args.zig");
const cli_diags = @import("../cli/diagnostics.zig");
const win32_session_state = @import("../apprt/win32_session_state.zig");

const conditional = @import("conditional.zig");
const Conditional = conditional.Conditional;
const file_load = @import("file_load.zig");
const formatterpkg = @import("formatter.zig");
const themepkg = @import("theme.zig");
const url = @import("url.zig");
const MetricModifier = FontMetrics.Modifier;
const help_strings = @import("help_strings");
pub const Command = @import("command.zig").Command;
const RepeatableReadableIO = @import("io.zig").RepeatableReadableIO;
const RepeatableStringMap = @import("RepeatableStringMap.zig");
const ProfileMap = @import("profile_map.zig");
pub const Path = @import("path.zig").Path;
pub const RepeatablePath = @import("path.zig").RepeatablePath;
const windows_shell = @import("windows_shell.zig");
const pane_launch = @import("pane_launch.zig");
const ClipboardCodepointMap = @import("ClipboardCodepointMap.zig");
const KeyRemapSet = @import("../input/key_mods.zig").RemapSet;
pub const WindowPaddingBalance = @import("../renderer/size.zig").PaddingBalance;
const string = @import("string.zig");
const Limit = @import("limit.zig").Limit;

const cli = struct {
    const args = cli_args;
    const CompatibilityHandler = cli_args.CompatibilityHandler;
    const compatibilityRenamed = cli_args.compatibilityRenamed;
    const Diagnostic = cli_diags.Diagnostic;
    const DiagnosticList = cli_diags.DiagnosticList;
    const Location = cli_diags.Location;
};

// We do this instead of importing all of terminal/main.zig to
// limit the dependency graph. This is important because some things
// like the `ghostty-build-data` binary depend on the Config but don't
// want to include all the other stuff.
const terminal = struct {
    const CursorStyle = @import("../terminal/cursor.zig").Style;
    const color = @import("../terminal/color.zig");
    const selection_codepoints = @import("../terminal/selection_codepoints.zig");
    const style = @import("../terminal/style.zig");
};

const log = std.log.scoped(.config);

pub const window_save_state_scrollback_max_lines: u32 = @intCast(win32_session_state.max_scrollback_lines);

/// Key is an enum of all the available configuration keys. This is used
/// when paired with diff to determine what fields have changed in a config,
/// amongst other things.
pub const Key = key: {
    const field_infos = @typeInfo(Config).@"struct".field_names;
    var names: [field_infos.len][]const u8 = undefined;
    var raw_values: [field_infos.len]comptime_int = undefined;
    var i: usize = 0;
    for (field_infos, &names, &raw_values) |field, *name, *raw| {
        // Ignore fields starting with "_" since they're internal and
        // not copied ever.
        if (field[0] == '_') continue;

        name.* = field;
        raw.* = i;
        i += 1;
    }

    const TagInt = std.math.IntFittingRange(0, field_infos.len - 1);
    var values: [i]TagInt = undefined;
    for (raw_values[0..i], &values) |raw, *val| {
        val.* = raw;
    }

    break :key @Enum(TagInt, .exhaustive, names[0..i], &values);
};

/// Returns the value type for a key.
pub fn Value(comptime key: Key) type {
    const field_type = comptime field_type: {
        @setEvalBranchQuota(100_000);

        const fields = @typeInfo(Config).@"struct".field_names;
        for (fields) |field_name| {
            if (!@hasField(Key, field_name)) continue;
            if (@field(Key, field_name) == key) {
                break :field_type @FieldType(Config, field_name);
            }
        }

        unreachable;
    };

    return field_type;
}

/// Used on Unixes for some defaults.
const c = @import("posix_c");

pub const compatibility = std.StaticStringMap(
    cli.CompatibilityHandler(Config),
).initComptime(&.{
    // Ghostty 1.1 introduced background-blur support for Linux which
    // doesn't support a specific radius value. The renaming is to let
    // one field be used for both platforms (macOS retained the ability
    // to set a radius).
    .{ "background-blur-radius", cli.compatibilityRenamed(Config, "background-blur") },

    // Ghostty 1.2 renamed all our adw options to gtk because we now have
    // a hard dependency on libadwaita.
    .{ "adw-toolbar-style", cli.compatibilityRenamed(Config, "gtk-toolbar-style") },

    // Ghostty 1.2 removed the `hidden` value from `gtk-tabs-location` and
    // moved it to `window-show-tab-bar`.
    .{ "gtk-tabs-location", compatGtkTabsLocation },

    // Ghostty 1.2 lets you set `cell-foreground` and `cell-background`
    // to match the cell foreground and background colors, respectively.
    // This can be used with `cursor-color` and `cursor-text` to recreate
    // this behavior. This applies to selection too.
    .{ "cursor-invert-fg-bg", compatCursorInvertFgBg },
    .{ "selection-invert-fg-bg", compatSelectionInvertFgBg },

    // Ghostty 1.2 merged `bold-is-bright` into the new `bold-color`
    // by setting the value to "bright".
    .{ "bold-is-bright", compatBoldIsBright },

    // Ghostty 1.2 removed the "desktop" option and renamed it to "detect".
    // The semantics also changed slightly but this is the correct mapping.
    .{ "gtk-single-instance", compatGtkSingleInstance },

    // Ghostty 1.4 renamed `scrollback-limit` to `scrollback-limit-bytes`
    // when `scrollback-limit-lines` was added so the units are explicit.
    .{ "scrollback-limit", cli.compatibilityRenamed(Config, "scrollback-limit-bytes") },

    // Ghostty 1.4 updated "copy-on-select", allow copying to the selection
    // clipboard (on supported operating systems), the system clipboard, or
    // both. The semantics also changed but this is the correct mapping.
    // See: https://github.com/ghostty-org/ghostty/pull/12604
    .{ "copy-on-select", compatCopyOnSelect },
});

/// Set noctty's graphical user interface language to a language other than the
/// system default language. For example:
///
///     language = de
///
/// will force the strings in noctty's graphical user interface to be in German
/// rather than the system default.
///
/// This will not affect the language used by programs run _within_ noctty.
/// Those will continue to use the default system language. There are also many
/// non-GUI elements in noctty that are not translated - this setting will have
/// no effect on those.
///
/// Warning: This setting cannot be reloaded at runtime. To change the language
/// you must fully restart noctty.
///
/// This has no effect in the Windows-only fork, whose interface is only in
/// English.
/// Available since 1.3.0.
language: ?[:0]const u8 = null,

/// Windows rendering backend. OpenGL is the default. D3D11 is beta, with
/// hardware, WARP software rendering, and OpenGL fallback in that order.
/// `d3d11-warp` explicitly uses software rendering for driver diagnostics.
/// Custom shaders and images use OpenGL. Backend choice applies to new
/// surfaces; unsupported features enabled by reload also trigger fallback.
/// If OpenGL cannot initialize, a healthy D3D11 pane keeps rendering text and
/// ignores unsupported images/effects with a visible notice.
///
/// When OpenGL cannot start (no driver, a version below 4.3, or a failed WGL
/// pixel format or context), `opengl`, set or left as the default, falls back
/// to D3D11 (hardware, then WARP) with a banner, and later surfaces in the
/// process start on D3D11 without trying OpenGL. noctty shows its startup
/// error only when D3D11 cannot start either. Set `d3d11` to skip the initial
/// OpenGL attempt unless custom shaders or a background image are configured.
/// Kitty images received later can still request OpenGL.
/// Safe mode uses WARP for the D3D11 fallback and device recovery, avoiding
/// a hardware driver that may have caused the crash.
/// Available since 1.3.132.
renderer: RendererBackend = .opengl,

/// OpenGL implementation for the entire Windows process, including switches
/// from D3D11 to OpenGL for images. The default "system" uses System32.
/// "mesa" loads mesa\opengl32.dll relative to noctty.exe instead. Install
/// a trusted matching-architecture Mesa distribution there yourself. Its
/// DLLs execute with your account's privileges. Missing Mesa is treated as
/// unavailable OpenGL without trying the system driver.
/// Restart all noctty processes to change this. Safe mode uses "system".
@"windows-opengl-driver": enum { system, mesa } = .system,

/// The font families to use.
///
/// You can generate the list of valid values using the CLI:
///
///     noctty +list-fonts
///
/// This configuration can be repeated multiple times to specify preferred
/// fallback fonts when the requested codepoint is not available in the primary
/// font. This is particularly useful for multiple languages, symbolic fonts,
/// etc.
///
/// Notes on emoji specifically: the default emoji fallback is platform
/// dependent. You can override this behavior by specifying a font family here
/// that contains emoji glyphs.
///
/// The specific styles (bold, italic, bold italic) do not need to be
/// explicitly set. If a style is not set, then the regular style (font-family)
/// will be searched for stylistic variants. If a stylistic variant is not
/// found, noctty will use the regular style. This prevents falling back to a
/// different font family just to get a style such as bold. This also applies
/// if you explicitly specify a font family for a style. For example, if you
/// set `font-family-bold = FooBar` and "FooBar" cannot be found, noctty will
/// use whatever font is set for `font-family` for the bold style.
///
/// Finally, some styles may be synthesized if they are not supported.
/// For example, if a font does not have an italic style and no alternative
/// italic font is specified, Ghostty will synthesize an italic style by
/// applying a slant to the regular style. If you want to disable these
/// synthesized styles then you can use the `font-style` configurations
/// as documented below.
///
/// You can disable styles completely by using the `font-style` set of
/// configurations. See the documentation for `font-style` for more information.
///
/// If you want to overwrite a previous set value rather than append a fallback,
/// specify the value as `""` (empty string) to reset the list and then set the
/// new values. For example:
///
///     font-family = ""
///     font-family = "My Favorite Font"
///
/// Setting any of these as CLI arguments will automatically clear the
/// values set in configuration files so you don't need to specify
/// `--font-family=""` before setting a new value. You only need to specify
/// this within config files if you want to clear previously set values in
/// configuration files or on the CLI if you want to clear values set on the
/// CLI.
@"font-family": RepeatableString = .{},
@"font-family-bold": RepeatableString = .{},
@"font-family-italic": RepeatableString = .{},
@"font-family-bold-italic": RepeatableString = .{},

/// The named font style to use for each of the requested terminal font styles.
/// This looks up the style based on the font style string advertised by the
/// font itself. For example, "Iosevka Heavy" has a style of "Heavy".
///
/// You can also use these fields to completely disable a font style. If you set
/// the value of the configuration below to literal `false` then that font style
/// will be disabled. If the running program in the terminal requests a disabled
/// font style, the regular font style will be used instead.
///
/// These are only valid if its corresponding font-family is also specified. If
/// no font-family is specified, then the font-style is ignored unless you're
/// disabling the font style.
@"font-style": FontStyle = .{ .default = {} },
@"font-style-bold": FontStyle = .{ .default = {} },
@"font-style-italic": FontStyle = .{ .default = {} },
@"font-style-bold-italic": FontStyle = .{ .default = {} },

/// Control whether noctty should synthesize a style if the requested style is
/// not available in the specified font-family.
///
/// noctty can synthesize bold, italic, and bold italic styles if the font
/// does not have a specific style. For bold, this is done by drawing an
/// outline around the glyph of varying thickness. For italic, this is done by
/// applying a slant to the glyph. For bold italic, both of these are applied.
///
/// Synthetic styles are not perfect and will generally not look as good
/// as a font that has the style natively. However, they are useful to
/// provide styled text when the font does not have the style.
///
/// Set this to "false" or "true" to disable or enable synthetic styles
/// completely. You can disable specific styles using "no-bold", "no-italic",
/// and "no-bold-italic". You can disable multiple styles by separating them
/// with a comma. For example, "no-bold,no-italic".
///
/// Available style keys are: `bold`, `italic`, `bold-italic`.
///
/// If synthetic styles are disabled, then the regular style will be used
/// instead if the requested style is not available. If the font has the
/// requested style, then the font will be used as-is since the style is
/// not synthetic.
///
/// Warning: An easy mistake is to disable `bold` or `italic` but not
/// `bold-italic`. Disabling only `bold` or `italic` will NOT disable either
/// in the `bold-italic` style. If you want to disable `bold-italic`, you must
/// explicitly disable it. You cannot partially disable `bold-italic`.
///
/// By default, synthetic styles are enabled.
@"font-synthetic-style": FontSyntheticStyle = .{},

/// Apply a font feature. To enable multiple font features you can repeat
/// this multiple times or use a comma-separated list of feature settings.
///
/// The syntax for feature settings is as follows, where `feat` is a feature:
///
///   * Enable features with e.g. `feat`, `+feat`, `feat on`, `feat=1`.
///   * Disabled features with e.g. `-feat`, `feat off`, `feat=0`.
///   * Set a feature value with e.g. `feat=2`, `feat = 3`, `feat 4`.
///   * Feature names may be wrapped in quotes, meaning this config should be
///     syntactically compatible with the `font-feature-settings` CSS property.
///
/// The syntax is fairly loose, but invalid settings will be silently ignored.
///
/// The font feature will apply to all fonts rendered by noctty. A future
/// enhancement will allow targeting specific faces.
///
/// To disable programming ligatures, use `-calt` since this is the typical
/// feature name for programming ligatures. To look into what font features
/// your font has and what they do, use a font inspection tool such as
/// [fontdrop.info](https://fontdrop.info).
///
/// To generally disable most ligatures, use `-calt, -liga, -dlig`.
@"font-feature": RepeatableString = .{},

/// Font size in points. This value can be a non-integer and the nearest integer
/// pixel size will be selected. If you have a high dpi display where 1pt = 2px
/// then you can get an odd numbered pixel size by specifying a half point.
///
/// For example, 13.5pt @ 2px/pt = 27px
///
/// Changing this configuration at runtime will only affect existing
/// terminals that have NOT manually adjusted their font size in some way
/// (e.g. increased or decreased the font size). Terminals that have manually
/// adjusted their font size will retain their manually adjusted size.
/// Otherwise, the font size of existing terminals will be updated on
/// reload.
///
@"font-size": f32 = 12,

/// A repeatable configuration to set one or more font variations values for
/// a variable font. A variable font is a single font, usually with a filename
/// ending in `-VF.ttf` or `-VF.otf` that contains one or more configurable axes
/// for things such as weight, slant, etc. Not all fonts support variations;
/// only fonts that explicitly state they are variable fonts will work.
///
/// The format of this is `id=value` where `id` is the axis identifier. An axis
/// identifier is always a 4 character string, such as `wght`. To get the list
/// of supported axes, look at your font documentation or use a font inspection
/// tool.
///
/// Invalid ids and values are usually ignored. For example, if a font only
/// supports weights from 100 to 700, setting `wght=800` will do nothing (it
/// will not be clamped to 700). You must consult your font's documentation to
/// see what values are supported.
///
/// Common axes are: `wght` (weight), `slnt` (slant), `ital` (italic), `opsz`
/// (optical size), `wdth` (width), `GRAD` (gradient), etc.
@"font-variation": RepeatableFontVariation = .{},
@"font-variation-bold": RepeatableFontVariation = .{},
@"font-variation-italic": RepeatableFontVariation = .{},
@"font-variation-bold-italic": RepeatableFontVariation = .{},

/// Force one or a range of Unicode codepoints to map to a specific named font.
/// This is useful if you want to support special symbols or if you want to use
/// specific glyphs that render better for your specific font.
///
/// The syntax is `codepoint=fontname` where `codepoint` is either a single
/// codepoint or a range. Codepoints must be specified as full Unicode
/// hex values, such as `U+ABCD`. Codepoints ranges are specified as
/// `U+ABCD-U+DEFG`. You can specify multiple ranges for the same font separated
/// by commas, such as `U+ABCD-U+DEFG,U+1234-U+5678=fontname`. The font name is
/// the same value as you would use for `font-family`.
///
/// This configuration can be repeated multiple times to specify multiple
/// codepoint mappings.
///
/// Changing this configuration at runtime will only affect new terminals,
/// i.e. new windows, tabs, etc.
@"font-codepoint-map": RepeatableCodepointMap = .{},

/// Map specific Unicode codepoints to replacement values when copying text
/// to clipboard.
///
/// This configuration allows you to replace specific Unicode characters with
/// other characters or strings when copying terminal content to the clipboard.
/// This is useful for converting special terminal symbols to more compatible
/// characters for pasting into other applications.
///
/// The syntax is similar to `font-codepoint-map`:
/// - Single codepoint: `U+1234=U+ABCD` or `U+1234=replacement_text`
/// - Codepoint range: `U+1234-U+5678=U+ABCD`
///
/// Examples:
/// - `clipboard-codepoint-map = U+2500=U+002D` (box drawing horizontal → hyphen)
/// - `clipboard-codepoint-map = U+2502=U+007C` (box drawing vertical → pipe)
/// - `clipboard-codepoint-map = U+03A3=SUM` (Greek sigma → "SUM")
///
/// This configuration can be repeated multiple times to specify multiple
/// mappings. Later entries take priority over earlier ones for overlapping
/// ranges.
///
/// Note: This only applies to text copying operations, not URL copying.
@"clipboard-codepoint-map": RepeatableClipboardCodepointMap = .{},

/// Draw fonts with a thicker stroke. On Windows this thickens FreeType
/// grayscale outlines before cell fitting, without changing the cell grid.
/// Bitmap fonts and color emoji are unchanged.
@"font-thicken": bool = false,

/// Strength of thickening when `font-thicken` is enabled.
///
/// Valid values are integers between `0` and `255`. `0` does not correspond to
/// *no* thickening, rather it corresponds to the lightest available thickening.
///
/// Has no effect when `font-thicken` is set to `false`.
/// Scales with font size and DPI, up to 1/32 em. When synthetic bold is
/// needed, the stronger stroke is used instead of adding both amounts.
@"font-thicken-strength": u8 = 255,

/// Locations to break font shaping into multiple runs.
///
/// A "run" is a contiguous segment of text that is shaped together. "Shaping"
/// is the process of converting text (codepoints) into glyphs (renderable
/// characters). This is how ligatures are formed, among other things.
/// For example, if a coding font turns "!=" into a single glyph, then it
/// must see "!" and "=" next to each other in a single run. When a run
/// is broken, the text is shaped separately. To continue our example, if
/// "!" is at the end of one run and "=" is at the start of the next run,
/// then the ligature will not be formed.
///
/// Ghostty breaks runs at certain points to improve readability or usability.
/// For example, Ghostty by default will break runs under the cursor so that
/// text editing can see the individual characters rather than a ligature.
/// This configuration lets you configure this behavior.
///
/// Combine values with a comma to set multiple options. Prefix an
/// option with "no-" to disable it. Enabling and disabling options
/// can be done at the same time.
///
/// Available options:
///
///   * `cursor` - Break runs under the cursor.
///
/// Available since: 1.2.0
@"font-shaping-break": FontShapingBreak = .{},

/// What color space to use when performing alpha blending.
///
/// This affects the appearance of text and of any images with transparency.
/// Additionally, custom shaders will receive colors in the configured space.
///
/// In the Windows-only fork the default is `linear-corrected`.
///
/// Valid values:
///
/// * `native` - Perform alpha blending in the native color space for the OS.
///
/// * `linear` - Perform alpha blending in linear space. This will eliminate
///   the darkening artifacts around the edges of text that are very visible
///   when certain color combinations are used (e.g. red / green), but makes
///   dark text look much thinner than normal and light text much thicker.
///   This is also sometimes known as "gamma correction".
///
/// * `linear-corrected` - Same as `linear`, but with a correction step applied
///   for text that makes it look nearly or completely identical to `native`,
///   but without any of the darkening artifacts.
///
/// Available since: 1.1.0
@"alpha-blending": AlphaBlending = .@"linear-corrected",

/// All of the configurations behavior adjust various metrics determined by the
/// font. The values can be integers (1, -1, etc.) or a percentage (20%, -15%,
/// etc.). In each case, the values represent the amount to change the original
/// value.
///
/// For example, a value of `1` increases the value by 1; it does not set it to
/// literally 1. A value of `20%` increases the value by 20%. And so on.
///
/// There is little to no validation on these values so the wrong values (e.g.
/// `-100%`) can cause the terminal to be unusable. Use with caution and reason.
///
/// Some values are clamped to minimum or maximum values. This can make it
/// appear that certain values are ignored. For example, many `*-thickness`
/// adjustments cannot go below 1px.
///
/// `adjust-cell-height` has some additional behaviors to describe:
///
///   * The font will be centered vertically in the cell.
///
///   * The cursor will remain the same size as the font, but may be
///     adjusted separately with `adjust-cursor-height`.
///
///   * Powerline glyphs will be adjusted along with the cell height so
///     that things like status lines continue to look aligned.
@"adjust-cell-width": ?MetricModifier = null,
@"adjust-cell-height": ?MetricModifier = null,
/// Distance in pixels or percentage adjustment from the bottom of the cell to the text baseline.
/// Increase to move baseline UP, decrease to move baseline DOWN.
/// See the notes about adjustments in `adjust-cell-width`.
@"adjust-font-baseline": ?MetricModifier = null,
/// Distance in pixels or percentage adjustment from the top of the cell to the top of the underline.
/// Increase to move underline DOWN, decrease to move underline UP.
/// See the notes about adjustments in `adjust-cell-width`.
@"adjust-underline-position": ?MetricModifier = null,
/// Thickness in pixels of the underline.
/// See the notes about adjustments in `adjust-cell-width`.
@"adjust-underline-thickness": ?MetricModifier = null,
/// Distance in pixels or percentage adjustment from the top of the cell to the top of the strikethrough.
/// Increase to move strikethrough DOWN, decrease to move strikethrough UP.
/// See the notes about adjustments in `adjust-cell-width`.
@"adjust-strikethrough-position": ?MetricModifier = null,
/// Thickness in pixels or percentage adjustment of the strikethrough.
/// See the notes about adjustments in `adjust-cell-width`.
@"adjust-strikethrough-thickness": ?MetricModifier = null,
/// Distance in pixels or percentage adjustment from the top of the cell to the top of the overline.
/// Increase to move overline DOWN, decrease to move overline UP.
/// See the notes about adjustments in `adjust-cell-width`.
@"adjust-overline-position": ?MetricModifier = null,
/// Thickness in pixels or percentage adjustment of the overline.
/// See the notes about adjustments in `adjust-cell-width`.
@"adjust-overline-thickness": ?MetricModifier = null,
/// Thickness in pixels or percentage adjustment of the bar cursor and outlined rect cursor.
/// See the notes about adjustments in `adjust-cell-width`.
@"adjust-cursor-thickness": ?MetricModifier = null,
/// Height in pixels or percentage adjustment of the cursor. Currently applies to all cursor types:
/// bar, rect, and outlined rect.
/// See the notes about adjustments in `adjust-cell-width`.
@"adjust-cursor-height": ?MetricModifier = null,
/// Thickness in pixels or percentage adjustment of box drawing characters.
/// See the notes about adjustments in `adjust-cell-width`.
@"adjust-box-thickness": ?MetricModifier = null,
/// Height in pixels or percentage adjustment of maximum height for nerd font icons.
///
/// A positive (negative) value will increase (decrease) the maximum icon
/// height. This may not affect all icons equally: the effect depends on whether
/// the default size of the icon is height-constrained, which in turn depends on
/// the aspect ratio of both the icon and your primary font.
///
/// Certain icons designed for box drawing and terminal graphics, such as
/// Powerline symbols, are not affected by this option.
///
/// See the notes about adjustments in `adjust-cell-width`.
///
/// Available in: 1.2.0
@"adjust-icon-height": ?MetricModifier = null,

/// The method to use for calculating the cell width of a grapheme cluster.
/// The default value is `unicode` which uses the Unicode standard to determine
/// grapheme width. This results in correct grapheme width but may result in
/// cursor-desync issues with some programs (such as shells) that may use a
/// legacy method such as `wcswidth`.
///
/// Valid values are:
///
/// * `legacy` - Use a legacy method to determine grapheme width, such as
///   wcswidth This maximizes compatibility with legacy programs but may result
///   in incorrect grapheme width for certain graphemes such as skin-tone
///   emoji, non-English characters, etc.
///
///   This is called "legacy" and not something more specific because the
///   behavior is undefined and we want to retain the ability to modify it.
///   For example, we may or may not use libc `wcswidth` now or in the future.
///
/// * `unicode` - Use the Unicode standard to determine grapheme width.
///
/// If a running program explicitly enables terminal mode 2027, then `unicode`
/// width will be forced regardless of this configuration. When mode 2027 is
/// reset, this configuration will be used again.
///
/// This configuration can be changed at runtime but will not affect existing
/// terminals. Only new terminals will use the new configuration.
@"grapheme-width-method": GraphemeWidthMethod = .unicode,

/// FreeType load flags to enable. The format of this is a list of flags to
/// enable separated by commas. If you prefix a flag with `no-` then it is
/// disabled. If you omit a flag, its default value is used, so you must
/// explicitly disable flags you don't want. You can also use `true` or `false`
/// to turn all flags on or off.
///
/// This configuration only applies to Ghostty builds that use FreeType.
/// This is usually the case only for Linux builds. macOS uses CoreText
/// and does not have an equivalent configuration.
///
/// Available flags:
///
///   * `hinting` - Enable or disable hinting. Enabled by default.
///
///   * `force-autohint` - Always use the freetype auto-hinter instead of
///     the font's native hinter. Disabled by default.
///
///   * `monochrome` - Instructs renderer to use 1-bit monochrome rendering.
///     This will disable anti-aliasing, and probably not look very good unless
///     you're using a pixel font. Disabled by default.
///
///   * `autohint` - Enable the freetype auto-hinter. Enabled by default.
///
///   * `light` - Use a light hinting style, better preserving glyph shapes.
///     This is the most common setting in GTK apps and therefore also Ghostty's
///     default. This has no effect if `monochrome` is enabled. Enabled by
///     default.
///
/// Example: `hinting`, `no-hinting`, `force-autohint`, `no-force-autohint`
@"freetype-load-flags": FreetypeLoadFlags = .{},

/// A theme to use. This can be a built-in theme name, a custom theme
/// name, or an absolute path to a custom theme file. noctty also supports
/// specifying a different theme to use for light and dark mode. Each
/// option is documented below.
///
/// If the theme is an absolute pathname, noctty will attempt to load that
/// file as a theme. If that file does not exist or is inaccessible, an error
/// will be logged and no other directories will be searched.
///
/// If the theme is not an absolute pathname, two different directories will be
/// searched for a file name that matches the theme. This is case sensitive on
/// systems with case-sensitive filesystems. It is an error for a theme name to
/// include path separators unless it is an absolute pathname.
///
/// The first directory is the `themes` subdirectory of your noctty
/// configuration directory. This is `%LOCALAPPDATA%\noctty\themes`, or
/// `$XDG_CONFIG_HOME/noctty/themes` if `XDG_CONFIG_HOME` is set. In portable
/// mode it is the `themes` folder beside `noctty.exe`.
///
/// The second directory is the `themes` subdirectory of the noctty resources
/// directory. noctty ships with a multitude of themes that will be installed
/// into this directory. In this Windows fork, the bundled themes live in the
/// `share/ghostty/themes` directory next to the built application. When
/// running from the source tree, this is typically `zig-out/share/ghostty/themes`.
///
/// To see a list of available themes, run `noctty +list-themes`.
///
/// A theme file is simply another noctty configuration file. They share
/// the same syntax and can set most configuration options. A theme is not
/// limited to colors, so only use theme files from sources you trust. The
/// built-in themes are audited to only set safe configuration options.
///
/// Some options cannot be set within theme files. The reason these are not
/// supported should be self-evident. A theme file cannot set `theme` or
/// `config-file`. At the time of writing this, noctty will not show any
/// warnings or errors if you set these options in a theme file but they will
/// be silently ignored.
///
/// Any additional colors specified via background, foreground, palette, etc.
/// will override the colors specified in the theme.
///
/// To specify a different theme for light and dark mode, use the following
/// syntax: `light:theme-name,dark:theme-name`. For example:
/// `light:Rose Pine Dawn,dark:Rose Pine`. Whitespace around all values are
/// trimmed and order of light and dark does not matter. Both light and dark
/// must be specified in this form. In this form, the theme used will be
/// based on the current desktop environment theme.
///
/// There are some known bugs with light/dark mode theming. These will
/// be fixed in a future update:
///
///   - macOS: titlebar tabs style is not updated when switching themes.
theme: ?Theme = null,

/// Background color for the window.
/// Specified as either hex (`#RRGGBB` or `RRGGBB`) or a named X11 color.
background: Color = .{ .r = 0x28, .g = 0x2C, .b = 0x34 },

/// Foreground color for the window.
/// Specified as either hex (`#RRGGBB` or `RRGGBB`) or a named X11 color.
foreground: Color = .{ .r = 0xFF, .g = 0xFF, .b = 0xFF },

/// Background image for the terminal.
///
/// This should be a path to a PNG or JPEG file, other image formats are
/// not yet supported.
///
/// The background image is currently per-terminal, not per-window. If
/// you are a heavy split user, the background image will be repeated across
/// splits. A future improvement to noctty will address this.
///
/// WARNING: Background images are currently duplicated in VRAM per-terminal.
/// For sufficiently large images, this could lead to a large increase in
/// memory usage (specifically VRAM usage). A future noctty improvement
/// will resolve this by sharing image textures across terminals.
///
/// Available since: 1.2.0
@"background-image": ?Path = null,

/// Background image opacity.
///
/// This is relative to the value of `background-opacity`.
///
/// A value of `1.0` (the default) will result in the background image being
/// placed on top of the general background color, and then the combined result
/// will be adjusted to the opacity specified by `background-opacity`.
///
/// A value less than `1.0` will result in the background image being mixed
/// with the general background color before the combined result is adjusted
/// to the configured `background-opacity`.
///
/// A value greater than `1.0` will result in the background image having a
/// higher opacity than the general background color. For instance, if the
/// configured `background-opacity` is `0.5` and `background-image-opacity`
/// is set to `1.5`, then the final opacity of the background image will be
/// `0.5 * 1.5 = 0.75`.
///
/// Available since: 1.2.0
@"background-image-opacity": f32 = 1.0,

/// Background image position.
///
/// Valid values are:
///   * `top-left`
///   * `top-center`
///   * `top-right`
///   * `center-left`
///   * `center`
///   * `center-right`
///   * `bottom-left`
///   * `bottom-center`
///   * `bottom-right`
///
/// The default value is `center`.
///
/// Available since: 1.2.0
@"background-image-position": BackgroundImagePosition = .center,

/// Background image fit.
///
/// Valid values are:
///
///  * `contain`
///
///    Preserving the aspect ratio, scale the background image to the largest
///    size that can still be contained within the terminal, so that the whole
///    image is visible.
///
///  * `cover`
///
///    Preserving the aspect ratio, scale the background image to the smallest
///    size that can completely cover the terminal. This may result in one or
///    more edges of the image being clipped by the edge of the terminal.
///
///  * `stretch`
///
///    Stretch the background image to the full size of the terminal, without
///    preserving the aspect ratio.
///
///  * `none`
///
///    Don't scale the background image.
///
/// The default value is `contain`.
///
/// Available since: 1.2.0
@"background-image-fit": BackgroundImageFit = .contain,

/// Whether to repeat the background image or not.
///
/// If this is set to true, the background image will be repeated if there
/// would otherwise be blank space around it because it doesn't completely
/// fill the terminal area.
///
/// The default value is `false`.
///
/// Available since: 1.2.0
@"background-image-repeat": bool = false,

/// The foreground and background color for selection. If this is not set, then
/// the selection color is just the inverted window background and foreground
/// (note: not to be confused with the cell bg/fg).
/// Specified as either hex (`#RRGGBB` or `RRGGBB`) or a named X11 color.
/// Since version 1.2.0, this can also be set to `cell-foreground` to match
/// the cell foreground color, or `cell-background` to match the cell
/// background color.
@"selection-foreground": ?TerminalColor = null,
@"selection-background": ?TerminalColor = null,

/// Whether to clear selected text when typing. This defaults to `true`.
/// This is typical behavior for most terminal emulators as well as
/// text input fields. If you set this to `false`, then the selected text
/// will not be cleared when typing.
///
/// "Typing" is specifically defined as any non-modifier (shift, control,
/// alt, etc.) keypress that produces data to be sent to the application
/// running within the terminal (e.g. the shell). Additionally, selection
/// is cleared when any preedit or composition state is started (e.g.
/// when typing languages such as Japanese).
///
/// If this is `false`, then the selection can still be manually
/// cleared by clicking once or by pressing `escape`.
///
/// Available since: 1.2.0
@"selection-clear-on-typing": bool = true,

/// Whether to clear selected text after copying. This defaults to `false`.
///
/// When set to `true`, the selection will be automatically cleared after
/// any copy operation that invokes the `copy_to_clipboard` keyboard binding.
/// Importantly, this will not clear the selection if the copy operation
/// was invoked via `copy-on-select`.
///
/// When set to `false`, the selection remains visible after copying, allowing
/// to see what was copied and potentially perform additional operations
/// on the same selection.
@"selection-clear-on-copy": bool = false,

/// Characters that mark word boundaries during text selection operations such
/// as double-clicking. When selecting a word, the selection will stop at any
/// of these characters.
///
/// This is similar to the `WORDCHARS` environment variable in zsh, except this
/// specifies the boundary characters rather than the word characters. The
/// default includes common delimiters and punctuation that typically separate
/// words in code and prose.
///
/// Each character in this string becomes a word boundary. Multi-byte UTF-8
/// characters are supported, but only single codepoints can be specified.
/// Multi-codepoint sequences (e.g. emoji) are not supported.
///
/// The null character (U+0000) is always treated as a boundary and does not
/// need to be included in this configuration.
///
/// Default: ``\t '"│`|:;,()[]{}<>$``
///
/// To add or remove specific characters, you can set this to a custom value.
/// For example, to treat semicolons as part of words:
///
///     selection-word-chars = "\t '\"│`|:,()[]{}<>$"
///
/// Available since: 1.3.0
@"selection-word-chars": SelectionWordChars = .{},

/// The minimum contrast ratio between the foreground and background colors.
/// The contrast ratio is a value between 1 and 21. A value of 1 allows for no
/// contrast (e.g. black on black). This value is the contrast ratio as defined
/// by the [WCAG 2.0 specification](https://www.w3.org/TR/WCAG20/).
///
/// If you want to avoid invisible text (same color as background), a value of
/// 1.1 is a good value. If you want to avoid text that is difficult to read, a
/// value of 3 or higher is a good value. The higher the value, the more likely
/// that text will become black or white.
///
/// This value does not apply to Emoji or images.
@"minimum-contrast": f64 = 1,

/// Color palette for the 256 color form that many terminal applications use.
/// The syntax of this configuration is `N=COLOR` where `N` is 0 to 255 (for
/// the 256 colors in the terminal color table) and `COLOR` is a typical RGB
/// color code such as `#AABBCC` or `AABBCC`, or a named X11 color. For example,
/// `palette = 5=#BB78D9` will set the 'purple' color.
///
/// The palette index can be in decimal, binary, octal, or hexadecimal.
/// Decimal is assumed unless a prefix is used: `0b` for binary, `0o` for octal,
/// and `0x` for hexadecimal.
///
/// For definitions on the color indices and what they canonically map to,
/// [see this cheat sheet](https://www.ditig.com/256-colors-cheat-sheet).
///
/// For most themes, you only need to set the first 16 colors (0–15) since the
/// rest of the palette (16–255) will be automatically generated by
/// default (see `palette-generate` for more details).
palette: Palette = .{},

/// Whether to automatically generate the extended 256 color palette
/// (indices 16–255) from the base 16 ANSI colors.
///
/// This lets theme authors specify only the base 16 colors and have the
/// rest of the palette be automatically generated in a consistent and
/// aesthetic way.
///
/// When enabled, the 6×6×6 color cube and 24-step grayscale ramp are
/// derived from interpolations of the base palette, giving a more cohesive
/// look. Colors that have been explicitly set via `palette` are never
/// overwritten.
///
/// The default value is false (disabled), because many legacy programs
/// using the 256-color palette hardcode assumptions about what these
/// colors are (mostly assuming the xterm 256 color palette). However, this
/// is still a very useful tool for theme authors and users who want
/// to customize their palette without having to specify all 256 colors.
///
/// For more information on how the generation works, see here:
/// https://gist.github.com/jake-stewart/0a8ea46159a7da2c808e5be2177e1783
///
/// Available since: 1.3.0
@"palette-generate": bool = false,

/// Invert the palette colors generated when `palette-generate` is enabled,
/// so that the colors go in reverse order. This allows palette-based
/// applications to work well in both light and dark mode since the
/// palettes are always relatively good colors.
///
/// This defaults to off because some legacy terminal applications
/// hardcode the assumption that palette indices 16–231 are ordered from
/// darkest to lightest, so enabling this would make them unreadable.
/// This is not a generally good assumption and we encourage modern
/// terminal applications to use the indices in a more semantic way.
///
/// This has no effect if `palette-generate` is disabled.
///
/// For more information see `palette-generate`.
///
/// Available since: 1.3.0
@"palette-harmonious": bool = false,

/// The color of the cursor. If this is not set, a default will be chosen.
///
/// Direct colors can be specified as either hex (`#RRGGBB` or `RRGGBB`)
/// or a named X11 color.
///
/// Additionally, special values can be used to set the color to match
/// other colors at runtime:
///
///   * `cell-foreground` - Match the cell foreground color.
///     (Available since: 1.2.0)
///
///   * `cell-background` - Match the cell background color.
///     (Available since: 1.2.0)
@"cursor-color": ?TerminalColor = null,

/// The opacity level (opposite of transparency) of the cursor. A value of 1
/// is fully opaque and a value of 0 is fully transparent. A value less than 0
/// or greater than 1 will be clamped to the nearest valid value. Note that a
/// sufficiently small value such as 0.3 may be effectively invisible and may
/// make it difficult to find the cursor.
@"cursor-opacity": f64 = 1.0,

/// The style of the cursor. This sets the default style. A running program can
/// still request an explicit cursor style using escape sequences (such as `CSI
/// q`). Shell configurations will often request specific cursor styles.
///
/// Note that shell integration will automatically set the cursor to a bar at
/// a prompt, regardless of this configuration. You can disable that behavior
/// by specifying `shell-integration-features = no-cursor` or disabling shell
/// integration entirely.
///
/// Valid values are:
///
///   * `block`
///   * `bar`
///   * `underline`
///   * `block_hollow`
@"cursor-style": terminal.CursorStyle = .block,

/// Sets the default blinking state of the cursor. This is just the default
/// state; running programs may override the cursor style using `DECSCUSR` (`CSI
/// q`).
///
/// If this is not set, the cursor blinks by default. Note that this is not the
/// same as a "true" value, as noted below.
///
/// If this is not set at all (`null`), then Ghostty will respect DEC Mode 12
/// (AT&T cursor blink) as an alternate approach to turning blinking on/off. If
/// this is set to any value other than null, DEC mode 12 will be ignored but
/// `DECSCUSR` will still be respected.
///
/// Valid values are:
///
///   * ` ` (blank)
///   * `true`
///   * `false`
@"cursor-style-blink": ?bool = null,

/// The color of the text under the cursor. If this is not set, a default will
/// be chosen.
/// Specified as either hex (`#RRGGBB` or `RRGGBB`) or a named X11 color.
/// Since version 1.2.0, this can also be set to `cell-foreground` to match
/// the cell foreground color, or `cell-background` to match the cell
/// background color.
@"cursor-text": ?TerminalColor = null,

/// Enables the ability to move the cursor at prompts by clicking on a
/// location in the prompt text.
///
/// This feature requires prompt marking via `OSC 133`. Some shells like Fish
/// (v4.1+) and Nu (0.111+) natively support this while others may require
/// additional configuration or Ghostty's shell integration features to be
/// enabled.
///
/// Depending on the shell, this works either by translating your click
/// position into a series of synthetic arrow key movements or by sending
/// a click event directly to the shell. In either case, some unexpected
/// behavior around edge cases is possible.
@"cursor-click-to-move": bool = true,

/// Hide the mouse immediately when typing. The mouse becomes visible again
/// when the mouse is used (button, movement, etc.). Platform-specific behavior
/// may dictate other scenarios where the mouse is shown.
@"mouse-hide-while-typing": bool = false,

/// When to scroll the surface to the bottom. The format of this is a list of
/// options to enable separated by commas. If you prefix an option with `no-`
/// then it is disabled. If you omit an option, its default value is used.
///
/// Available options:
///
/// - `keystroke` If set, scroll the surface to the bottom when the user
///   presses a key that results in data being sent to the PTY (basically
///   anything but modifiers or keybinds that are processed by Ghostty).
///
/// - `output` If set, scroll the surface to the bottom if there is new data
///   to display (e.g., when new lines are printed to the terminal).
///
/// The default is `keystroke, no-output`.
@"scroll-to-bottom": ScrollToBottom = .default,

/// Determines whether running programs can detect the shift key pressed with a
/// mouse click. Typically, the shift key is used to extend mouse selection.
///
/// The default value of `false` means that the shift key is not sent with
/// the mouse protocol and will extend the selection. This value can be
/// conditionally overridden by the running program with the `XTSHIFTESCAPE`
/// sequence.
///
/// The value `true` means that the shift key is sent with the mouse protocol
/// but the running program can override this behavior with `XTSHIFTESCAPE`.
///
/// The value `never` is the same as `false` but the running program cannot
/// override this behavior with `XTSHIFTESCAPE`. The value `always` is the
/// same as `true` but the running program cannot override this behavior with
/// `XTSHIFTESCAPE`.
///
/// If you always want shift to extend mouse selection even if the program
/// requests otherwise, set this to `never`.
///
/// Valid values are:
///
///   * `true`
///   * `false`
///   * `always`
///   * `never`
@"mouse-shift-capture": MouseShiftCapture = .false,

/// Enable or disable mouse reporting. When set to `false`, mouse events will
/// not be reported to terminal applications even if they request it. This
/// allows you to always use the mouse for selection and other terminal UI
/// interactions without applications capturing mouse input.
///
/// When set to `true` (the default), terminal applications can request mouse
/// reporting and will receive mouse events according to their requested mode.
///
/// This can be toggled at runtime using the `toggle_mouse_reporting` keybind
/// action.
@"mouse-reporting": bool = true,

/// Multiplier for scrolling distance with the mouse wheel.
///
/// A prefix of `precision:` or `discrete:` can be used to set the multiplier
/// only for scrolling with the specific type of devices. These can be
/// comma-separated to set both types of multipliers at the same time, e.g.
/// `precision:0.1,discrete:3`. If no prefix is used, the multiplier applies
/// to all scrolling devices. Specifying a prefix was introduced in Ghostty
/// 1.2.1.
///
/// The value will be clamped to [0.01, 10,000]. Both of these are extreme
/// and you're likely to have a bad experience if you set either extreme.
///
/// The default value is "3" for discrete devices and "1" for precision devices.
@"mouse-scroll-multiplier": MouseScrollMultiplier = .default,

/// The opacity level (opposite of transparency) of the background. A value of
/// 1 is fully opaque and a value of 0 is fully transparent. A value less than 0
/// or greater than 1 will be clamped to the nearest valid value.
///
/// This can be changed in the Windows-only fork without restarting Ghostty.
///
/// On Windows, a value below 0.999 shows in one of two ways (a value from
/// 0.999 up counts as opaque). With the default OpenGL renderer only the
/// terminal background is translucent: text, the tab strip, the title bar
/// and the other window chrome stay solid, and what is behind the window
/// shows through unblurred. A window with a pane on the Direct3D 11 beta
/// (`renderer = d3d11`), which presents with its alpha ignored, fades as a
/// whole instead, text and chrome included, as a layered window; once every
/// pane of it runs OpenGL (a D3D11 pane can fall back), only its background
/// is translucent. At 0 the window chrome's own background between and
/// around the panes keeps 1/255 of its color: effectively, not exactly,
/// transparent. High Contrast shows every window opaque, and
/// `background-blur` has no effect (see below).
@"background-opacity": f64 = 1.0,

/// Applies background opacity to cells with an explicit background color
/// set.
///
/// Normally, `background-opacity` is only applied to the window background.
/// If a cell has an explicit background color set, such as red, then that
/// background color will be fully opaque. An effect of this is that some
/// terminal applications that repaint the background color of the terminal
/// such as a Neovim and Tmux may not respect the `background-opacity`
/// (by design).
///
/// Setting this to `true` will apply the `background-opacity` to all cells
/// regardless of whether they have an explicit background color set or not.
///
/// On Windows, in a window whose background alone is translucent, an explicit
/// cell background is drawn at `background-opacity` over the translucent
/// window background, so it ends more opaque than the window's (0.75 at 0.5),
/// as it does upstream where the compositor keeps the window's alpha.
///
/// Available since: 1.2.0
@"background-opacity-cells": bool = false,

/// Whether to blur the background when `background-opacity` is less than 1.
///
/// Valid values are:
///
///   * a nonnegative integer specifying the *blur intensity*
///   * `false`, equivalent to a blur intensity of 0
///   * `true`, equivalent to the default blur intensity of 20, which is
///     reasonable for a good looking blur. Higher blur intensities may
///     cause strange rendering and performance issues.
///
/// In the Windows-only fork this setting is accepted but has no effect on
/// any Windows build, and enabling it logs a warning. noctty asks DWM for no
/// backdrop material such as Mica or Acrylic, so the background
/// `background-opacity` makes translucent shows what is behind the window
/// unblurred (and a window with a Direct3D 11 pane fades as a whole), and
/// blur intensities are ignored along with the rest of the setting.
@"background-blur": BackgroundBlur = .false,

/// The opacity level (opposite of transparency) of an unfocused split.
/// Unfocused splits by default are slightly faded out to make it easier to see
/// which split is focused. To disable this feature, set this value to 1.
///
/// A value of 1 is fully opaque and a value of 0 is fully transparent. Because
/// "0" is not useful (it makes the window look very weird), the minimum value
/// is 0.15. This value still looks weird but you can at least see what's going
/// on. A value outside of the range 0.15 to 1 will be clamped to the nearest
/// valid value.
///
/// On Windows the renderer draws the dim over the split's terminal content,
/// after any `custom-shader` (so a shader that dims an unfocused terminal
/// itself, for example through `iFocus`, dims it twice). The overlay
/// scrollbar and a docked search bar are not dimmed. The dim follows the
/// split each tab has selected, not keyboard focus, so the selected split of
/// a window that is not in front stays undimmed, and a zoomed split is never
/// dimmed. High Contrast turns it off.
@"unfocused-split-opacity": f64 = 0.7,

/// The color to dim the unfocused split. Unfocused splits are dimmed by
/// rendering a semi-transparent rectangle over the split. This sets the color of
/// that rectangle and can be used to carefully control the dimming effect.
///
/// This will default to the background color.
///
/// On Windows that is the configured `background`, not a color a program
/// sets with OSC 11.
///
/// Specified as either hex (`#RRGGBB` or `RRGGBB`) or a named X11 color.
@"unfocused-split-fill": ?Color = null,

/// The color of the split divider. If this is not set, a default will be chosen.
/// Specified as either hex (`#RRGGBB` or `RRGGBB`) or a named X11 color.
///
/// On Windows this colors the gap between split panes, but not the accent line
/// around the focused split. If it is not set, the window theme's divider color
/// is used. High Contrast uses the system colors instead.
///
/// Available since: 1.1.0
@"split-divider-color": ?Color = null,

/// Control when Ghostty preserves a zoomed split. Under normal circumstances,
/// any operation that changes focus or layout of the split tree in a window
/// will unzoom any zoomed split. This configuration allows you to control
/// this behavior.
///
/// This can be set to `navigation` to preserve the zoomed split state
/// when navigating to another split (e.g. via `goto_split`). This will
/// change the zoomed split to the newly focused split instead of unzooming.
///
/// Any options can also be prefixed with `no-` to disable that option.
///
/// Example: `split-preserve-zoom = navigation`
///
/// Available since: 1.3.0
@"split-preserve-zoom": SplitPreserveZoom = .{},

/// The foreground and background color for search matches. This only applies
/// to non-focused search matches, also known as candidate matches.
///
/// Valid values:
///
///   - Hex (`#RRGGBB` or `RRGGBB`)
///   - Named X11 color
///   - "cell-foreground" to match the cell foreground color
///   - "cell-background" to match the cell background color
///
/// The default value is black text on a golden yellow background.
@"search-foreground": TerminalColor = .{ .color = .{ .r = 0, .g = 0, .b = 0 } },
@"search-background": TerminalColor = .{ .color = .{ .r = 0xFF, .g = 0xE0, .b = 0x82 } },

/// The foreground and background color for the currently selected search match.
/// This is the focused match that will be jumped to when using next/previous
/// search navigation.
///
/// Valid values:
///
///   - Hex (`#RRGGBB` or `RRGGBB`)
///   - Named X11 color
///   - "cell-foreground" to match the cell foreground color
///   - "cell-background" to match the cell background color
///
/// The default value is black text on a soft peach background.
@"search-selected-foreground": TerminalColor = .{ .color = .{ .r = 0, .g = 0, .b = 0 } },
@"search-selected-background": TerminalColor = .{ .color = .{ .r = 0xF2, .g = 0xA5, .b = 0x7E } },

/// The command to run, usually a shell. If this is not an absolute path, it'll
/// be looked up in the `PATH`. If this is not set, a default will be looked up
/// from your system. The rules for the default lookup are:
///
///   * `SHELL` environment variable
///
///   * `passwd` entry (user information)
///
/// On Windows the `SHELL` variable and `passwd` do not apply. The default is
/// PowerShell 7 (`pwsh.exe`) when it is found on `PATH`, else Windows
/// PowerShell, else Command Prompt (`cmd.exe`). WSL is never the default,
/// because `wsl.exe --status` can report a healthy installation when starting
/// a session would still fail; use `command = wsl.exe` to choose it. With
/// `default-profile` set, its profile runs in place of that default, and a
/// `command` set in a config file overrides it (reported as a config
/// problem; `--command` on the command line overrides it quietly).
/// `--command` and `--initial-command` on the command line win over those
/// lines in a file included with `config-file`, though it is read after the
/// command line. A launch
/// with `--safe-mode` always starts `cmd.exe /D`: no PowerShell profile and no
/// `AutoRun` command can get in the way of recovery.
///
/// This can contain additional arguments to run the command with. If additional
/// arguments are provided, the command will be executed using `/bin/sh -c`
/// to offload shell argument expansion.
///
/// In a config file, a command that both starts and ends with a double quote
/// loses that outer pair when it is read, as every config value does, so it
/// needs one more pair around it, which Settings writes.
///
/// To avoid shell expansion altogether, prefix the command with `direct:`, e.g.
/// `direct:nvim foo`. This will avoid the roundtrip to `/bin/sh` but will also
/// not support any shell parsing such as arguments with spaces, filepaths with
/// `~`, globs, etc. (Available since: 1.2.0)
///
/// You can also explicitly prefix the command with `shell:` to always wrap the
/// command in a shell. This can be used to ensure our heuristics to choose the
/// right mode are not used in case they are wrong. (Available since: 1.2.0)
///
/// This command will be used for all new terminal surfaces, i.e. new windows,
/// tabs, etc. If you want to run a command only for the first terminal surface
/// created when Ghostty starts, use the `initial-command` configuration.
///
/// Ghostty supports the common `-e` flag for executing a command with
/// arguments. For example, `ghostty -e fish --with --custom --args`.
/// This flag sets the `initial-command` configuration, see that for more
/// information.
command: ?Command = null,

/// This is the same as "command", but only applies to the first terminal
/// surface created when Ghostty starts. Subsequent terminal surfaces will use
/// the `command` configuration.
///
/// After the first terminal surface is created (or closed), there is no
/// way to run this initial command again automatically. As such, setting
/// this at runtime works but will only affect the next terminal surface
/// if it is the first one ever created.
///
/// If you're using the `ghostty` CLI there is also a shortcut to set this
/// with arguments directly: you can use the `-e` flag. For example: `ghostty -e
/// fish --with --custom --args`. The `-e` flag automatically forces some
/// other behaviors as well:
///
///   * Disables shell expansion since the input is expected to already
///     be shell-expanded by the upstream (e.g. the shell used to type in
///     the `ghostty -e` command).
///
///   * `single-instance=false` - This ensures that a new instance is
///     launched and the CLI args are respected.
///
///   * `quit-after-last-window-closed=true` - This ensures that the Ghostty
///     process will exit when the command exits. Additionally, the
///     `quit-after-last-window-closed-delay` is unset.
///
///   * `shell-integration=detect` (if not `none`) - This prevents forcibly
///     injecting any configured shell integration into the command's
///     environment. With `-e` its highly unlikely that you're executing a
///     shell and forced shell integration is likely to cause problems
///     (e.g. by wrapping your command in a shell, setting env vars, etc.).
///     This is a safety measure to prevent unexpected behavior. If you want
///     shell integration with a `-e`-executed command, you must either
///     name your binary appropriately or source the shell integration script
///     manually.
///
/// `-e` wins over a file `config-file` names, which is read after the
/// command line: the command and the settings above are applied again once
/// every config file has been read, with or without a theme. An `-e` with
/// nothing after it is refused and changes nothing.
@"initial-command": ?Command = null,

/// Controls when command finished notifications are sent. There are
/// three options:
///
/// * `never` - Never send notifications (the default).
/// * `unfocused` - Only send notifications if the surface that the command is
///   running in is not focused.
/// * `always` - Always send notifications.
///
/// Command finished notifications requires that either shell integration is
/// enabled, or that your shell sends OSC 133 escape sequences to mark the start
/// and end of commands.
///
/// On GTK, there is a context menu item that will enable command finished
/// notifications for a single command, overriding the `never` and `unfocused`
/// options.
///
/// Available since 1.3.0.
@"notify-on-command-finish": NotifyOnCommandFinish = .never,

/// If command finished notifications are enabled, this controls how the user is
/// notified.
///
/// Available options:
///
/// * `bell` - enabled by default
/// * `notify` - disabled by default
///
/// Options can be combined by listing them as a comma separated list. Options
/// can be negated by prefixing them with `no-`. For example `no-bell,notify`.
///
/// Available since 1.3.0.
@"notify-on-command-finish-action": NotifyOnCommandFinishAction = .{
    .bell = true,
    .notify = false,
},

/// If command finished notifications are enabled, this controls how long a
/// command must have been running before a notification will be sent. The
/// default is five seconds.
///
/// The duration is specified as a series of numbers followed by time units.
/// Whitespace is allowed between numbers and units. Each number and unit will
/// be added together to form the total duration.
///
/// The allowed time units are as follows:
///
///   * `y` - 365 SI days, or 8760 hours, or 31536000 seconds. No adjustments
///     are made for leap years or leap seconds.
///   * `d` - one SI day, or 86400 seconds.
///   * `h` - one hour, or 3600 seconds.
///   * `m` - one minute, or 60 seconds.
///   * `s` - one second.
///   * `ms` - one millisecond, or 0.001 second.
///   * `us` or `µs` - one microsecond, or 0.000001 second.
///   * `ns` - one nanosecond, or 0.000000001 second.
///
/// Examples:
///   * `1h30m`
///   * `45s`
///
/// Units can be repeated and will be added together. This means that
/// `1h1h` is equivalent to `2h`. This is confusing and should be avoided.
/// A future update may disallow this.
///
/// The maximum value is `584y 49w 23h 34m 33s 709ms 551µs 615ns`. Any
/// value larger than this will be clamped to the maximum value.
///
/// Available since 1.3.0
@"notify-on-command-finish-after": Duration = .{ .duration = 5 * std.time.ns_per_s },

/// Extra environment variables to pass to commands launched in a terminal
/// surface. The format is `env=KEY=VALUE`.
///
/// `env = foo=bar`
/// `env = bar=baz`
///
/// Setting `env` to an empty string will reset the entire map to default
/// (empty).
///
/// `env =`
///
/// Setting a key to an empty string will remove that particular key and
/// corresponding value from the map.
///
/// `env = foo=bar`
/// `env = foo=`
///
/// will result in `foo` not being passed to the launched commands.
///
/// Setting a key multiple times will overwrite previous entries.
///
/// `env = foo=bar`
/// `env = foo=baz`
///
/// will result in `foo=baz` being passed to the launched commands.
///
/// These environment variables will override any existing environment
/// variables set by Ghostty. For example, if you set `GHOSTTY_RESOURCES_DIR`
/// then the value you set here will override the value Ghostty typically
/// automatically injects.
///
/// These environment variables _will not_ be passed to commands run by Ghostty
/// for other purposes, like `open` or `xdg-open` used to open URLs in your
/// browser.
///
/// Available since: 1.2.0
env: RepeatableStringMap = .{},

/// Set the child process's `PWD` environment variable to the starting
/// directory when available. This preserves logical paths through symlinks.
///
/// Set `inject-pwd = false` for programs that expect to manage `PWD`
/// themselves. This leaves inherited and explicitly configured values alone.
/// It does not change the starting directory or shell integration.
@"inject-pwd": bool = true,

/// Data to send as input to the command on startup.
///
/// The configured `command` will be launched using the typical rules,
/// then the data specified as this input will be written to the pty
/// before any other input can be provided.
///
/// The bytes are sent as-is with no additional encoding. Therefore, be
/// cautious about input that can contain control characters, because this
/// can be used to execute programs in a shell.
///
/// The format of this value is:
///
///   * `raw:<string>` - Send raw text as-is. This uses Zig string literal
///     syntax so you can specify control characters and other standard
///     escapes.
///
///   * `path:<path>` - Read a filepath and send the contents. The path
///     must be to a file with finite length. e.g. don't use a device
///     such as `/dev/stdin` or `/dev/urandom` as these will block
///     terminal startup indefinitely. Files are limited to 10MB
///     in size to prevent excessive memory usage. If you have files
///     larger than this you should write a script to read the file
///     and send it to the terminal.
///
/// If no valid prefix is found, it is assumed to be a `raw:` input.
/// This is an ergonomic choice to allow you to simply write
/// `input = "Hello, world!"` (a common case) without needing to prefix
/// every value with `raw:`.
///
/// This can be repeated multiple times to send more data. The data
/// is concatenated directly with no separator characters in between
/// (e.g. no newline).
///
/// If any of the input sources do not exist, then none of the input
/// will be sent. Input sources are not verified until the terminal
/// is starting, so missing paths will not show up in config validation.
///
/// Changing this configuration at runtime will only affect new
/// terminals.
///
/// Available since: 1.2.0
input: RepeatableReadableIO = .{},

/// If true, keep the terminal open after the command exits. Normally, the
/// terminal window closes when the running command (such as a shell) exits.
/// With this true, the terminal window will stay open until any keypress is
/// received.
///
/// This is primarily useful for scripts or debugging.
@"wait-after-command": bool = false,

/// The number of milliseconds of runtime below which we consider a process exit
/// to be abnormal. This is used to show an error message when the process exits
/// too quickly.
///
/// This threshold is applied in the Windows-only fork regardless of exit code.
@"abnormal-command-exit-runtime": u32 = 250,

/// The size of the scrollback buffer in bytes. This also includes the active
/// screen. No matter what this is set to, enough memory will always be
/// allocated for the visible screen and anything leftover is the limit for
/// the scrollback.
///
/// When this limit is reached, the oldest lines are removed from the
/// scrollback.
///
/// Scrollback is stored in memory and allocated lazily up to this limit, so
/// setting a very large limit does not immediately consume that amount of
/// memory. On supported systems with scrollback compression enabled, Ghostty
/// attempts to compress fully historical pages which are not currently visible
/// while the terminal is idle. This can reduce physical memory usage, depending
/// on the contents of the scrollback.
///
/// This limit always measures the uncompressed logical size of the terminal
/// pages. Compression does not allow Ghostty to retain more history than the
/// configured limit. Accessing compressed history restores it transparently
/// and may increase the terminal's physical memory usage again.
///
/// This size is per terminal surface, not for the entire application.
///
/// A separate maximum can be set with `scrollback-limit-lines`; if both limits
/// are set, then the first one reached will determine when scrollback is
/// removed.
///
/// The default is 10 MB (10,000,000 bytes). Set this to `unlimited` to remove
/// the byte limit, or to 0 for no scrollback.
///
/// This can be changed at runtime but will only affect new terminal surfaces.
@"scrollback-limit-bytes": Limit(usize, 10_000_000) = .default,

/// The maximum number of lines of scrollback to retain. This excludes
/// the active screen. Soft-wrapped lines count as multiple lines.
///
/// This limit is an estimate. Internally, Ghostty will only trim lines
/// up to the minimum allocation unit that is used internally (called a
/// "page"). The size of a page depends on how many styles, graphemes, etc.
/// take up the screen. In practice, this can be anywhere from a handful to
/// a couple hundred lines. Importantly, memory is capped either way.
/// This means that the actual limited lines will likely be slightly
/// higher in practice.
///
/// The default is `unlimited`. A separate maximum can be set with
/// `scrollback-limit-bytes`; if both limits are set, then the first one reached
/// will determine when scrollback is removed.
///
/// This can be changed at runtime but will only affect new terminal surfaces.
@"scrollback-limit-lines": Limit(usize, std.math.maxInt(usize)) = .default,

/// Whether to compress scrollback pages while the terminal is idle.
///
/// Ghostty does its best to only compress when idle and decompress
/// as needed. This means that compression doesn't lower IO throughput.
/// We recommend you keep it on.
///
/// The scrollback limit remains an uncompressed logical limit regardless of
/// this setting, so disabling compression can increase physical memory usage
/// but does not change how much history is retained.
///
/// Text-heavy terminal history generally compresses to approximately 10% to
/// 30% of its uncompressed page memory, corresponding to a 70% to 90% reduction
/// in physical memory for pages which are compressed. Compression savings are
/// content-dependent.
///
/// Note that the way Ghostty works is that we compress and discard the
/// physical/resident memory but we retain virtual mappings. You will not
/// see a decrease in virtual memory usage, but you will see a decrease
/// in physical/memory usage.
///
/// Changing this at runtime affects future compression work. Pages which are
/// already compressed remain compressed until their contents are accessed.
@"scrollback-compression": bool = true,

/// Control when the scrollbar is shown to scroll the scrollback buffer.
///
/// The default value is `system`.
///
/// Valid values:
///
///   * `system` - Respect the system settings for when to show scrollbars.
///
///   * `never` - Never show a scrollbar. You can still scroll using the mouse,
///     keybind actions, etc. but you will not have a visual UI widget showing
///     a scrollbar.
scrollbar: Scrollbar = .system,

/// Match a regular expression against the terminal text and open the matched
/// text with the system opener. This can be used to match URLs, file paths,
/// etc.
///
/// Links that are configured earlier take precedence over links that are
/// configured later.
///
/// A default link that matches a URL and opens it in the system opener always
/// exists. This can be disabled using `link-url`.
///
/// Each configured value is a regular expression, used as it is written: a
/// backslash is not doubled. As for every config value, one pair of quotes
/// around the whole value is removed, so a regular expression that starts or
/// ends with a space, or that itself starts and ends with a quote, needs such
/// a pair around it.
/// When it matches terminal text, the matched text opens with the system
/// opener using the same hover modifier behavior as `link-url`.
///
/// Specify this multiple times to configure multiple link matchers.
link: RepeatableLink = .{},

/// Regular expressions used by quick select to find targets in the visible
/// terminal viewport, written as `link` ones are. Specify this multiple times
/// to add patterns. An empty value clears the configured list. When the list
/// is empty, built-in URL, path, git SHA, IP address, and UUID patterns apply.
@"quick-select-patterns": QuickSelectPatterns = .{},

/// ASCII characters used to generate quick-select labels. The value must have
/// at least two characters, and letters must also be unique after ASCII case
/// folding. Quote the value to preserve leading or trailing spaces. Labels are
/// prefix-free, so a single character could only ever label one target.
@"quick-select-alphabet": QuickSelectAlphabet = .{},

/// Enable URL matching. URLs are matched on hover with control (Linux) or
/// command (macOS) pressed and open using the default system application for
/// the linked URL.
///
/// The URL matcher is always lowest priority of any configured links (see
/// `link`). If you want to customize URL matching, use `link` and disable this.
@"link-url": bool = true,

/// Enable hyperlinks created with the OSC 8 escape sequence. When disabled,
/// noctty does not use the target a program puts behind OSC 8 link text:
/// Ctrl+hover, Ctrl+click, the context menu's link selection and
/// `copy_url_to_clipboard` see only what `link` and `link-url` match in the
/// text itself.
///
/// Two things still show OSC 8 hyperlinks when disabled. A copy that
/// includes HTML, as the default copy bindings do, keeps a web, mail or ftp
/// target as a link. The Ctrl+hover highlight can still light an OSC 8
/// hyperlink when the hovered text is itself a matched URL.
///
/// This does not affect URL matching controlled by `link-url`.
///
/// Available since: 1.4.0
@"link-osc8": bool = true,

/// Show link previews for a matched URL.
///
/// When true, link previews are shown for all matched URLs. When false, link
/// previews are never shown. When set to "osc8", link previews are only shown
/// for hyperlinks created with the OSC 8 sequence (in this case, the link text
/// can differ from the link destination).
///
/// This has no effect in the Windows-only fork: links open, but no preview
/// is shown.
///
/// Available since: 1.2.0
@"link-previews": LinkPreviews = .true,

/// The editor a Ctrl+click on a compiler's file location, such as
/// `src\main.zig:142:9`, `src/app.ts:18` or `src\file.cs(12,3)`, opens the
/// file in, at that line and column. Quick select's open (Ctrl with a label)
/// does the same. Windows only. Unset by default: such a link then opens the
/// file with the app Windows sets for it, as any file link does.
///
/// The value is a Windows command line. Its first word is the editor's full
/// path, an `.exe` on a local drive, in double quotes when it holds a space;
/// noctty does not search `PATH`. The arguments may hold `{path}` (the file,
/// required), `{line}` and `{col}`, filled in inside the argument they are
/// in, so `{path}:{line}:{col}` stays one argument. A link that names only a
/// line gives `{col}` the value 1. Write `{path}` without quotes: noctty
/// quotes each argument itself, and starts the editor directly, without a
/// shell, so `%NAME%`, `&` and the like are passed as written. For example:
///
///     editor-command = "C:\Program Files\Microsoft VS Code\Code.exe" -g {path}:{line}:{col}
///     editor-command = C:\Users\me\AppData\Local\Programs\Zed\zed.exe {path}:{line}:{col}
///     editor-command = "C:\Program Files\Notepad++\notepad++.exe" -n{line} {path}
///
/// For VS Code, name `Code.exe`: the `code` command on `PATH` is a `.cmd`
/// script. A value that both starts and ends with a double quote loses that
/// outer pair when it is read, as every config value does, so such a value
/// needs one more pair around it:
///
///     editor-command = ""C:\Program Files\Microsoft VS Code\Code.exe" --goto "{path}:{line}:{col}""
///
/// The value is checked when the config loads, and a refused one is a config
/// problem: a program that is not a full path to an existing Windows
/// program this PC runs (an `.exe` whose headers are an x86, x64 or ARM64
/// Windows GUI or console program's, not a DLL's, a DOS program's or a
/// native-subsystem image's, that Windows maps as a program image without
/// running it; an x64 program runs on Windows 11 on ARM, not Windows 10 on
/// ARM), a script (`.cmd`, `.bat`, `.ps1`), a Scoop
/// shim, or a program that runs what it is given (cmd, PowerShell, pwsh,
/// WSL, bash, zsh, fish, Nushell, Elvish, Windows Script Host, mshta,
/// rundll32, Python, Perl, Ruby, PHP, Lua, Tcl, Node, Bun, Deno, Java and the
/// like, also under a version-numbered name such as `python3.12.exe`), and
/// arguments without `{path}` or with another `{name}`.
///
/// The editor opens only an existing file on a local drive that a Ctrl+click
/// would open anyway, never a program or script. A link to a folder, a URL or
/// any other target opens as before.
@"editor-command": ?EditorCommand = null,

/// Whether to start the window in a maximized state. This setting applies
/// to new windows and does not apply to tabs, splits, etc. However, this setting
/// will apply to all new windows, not just the first one.
///
/// On Windows this includes a window restored from the saved session (see
/// `window-save-state`) and a window opened from a named layout. A restored
/// window is maximized over the rect it was saved at, and that rect is the
/// one it returns to. It does not apply to the quick terminal or to a console
/// handed off as the default terminal, which starts in the show state its
/// program asked for. Changing it does not change windows that are already
/// open.
///
/// Available since: 1.1.0
maximize: bool = false,

/// Start new windows in fullscreen. This setting applies to new windows and
/// does not apply to tabs, splits, etc. However, this setting will apply to all
/// new windows, not just the first one.
///
/// On Windows it applies to the same windows as `maximize`. A window that
/// starts fullscreen leaves fullscreen to the window it would otherwise have
/// been, maximized when `maximize` is also set. The saved session does not
/// record fullscreen: a fullscreen window is saved as the window it leaves
/// fullscreen to. On the command line it needs a value: `--fullscreen=true`.
///
/// Allowable values are:
///
///   * `false` - Don't start in fullscreen (default)
///   * `true` - Start in native fullscreen
fullscreen: Fullscreen = .false,

/// The title noctty will use for the window. This will force the title of the
/// window to be this title at all times and noctty will ignore any set title
/// escape sequences programs (such as Neovim) may send.
///
/// If you want a blank title, set this to one or more spaces by quoting
/// the value. For example, `title = " "`. This effectively hides the title.
/// This is necessary because setting a blank value resets the title to the
/// default value of the running program.
///
/// This configuration can be reloaded at runtime. If it is set, the title
/// will update for all windows. If it is unset, the next title change escape
/// sequence will be honored but previous changes will not retroactively
/// be set. This latter case may require you to restart programs such as Neovim
/// to get the new title.
title: ?[:0]const u8 = null,

/// The setting that controls the noctty instance namespace.
///
/// In this Windows fork, this value is used as the instance identifier for
/// single-instance behavior and IPC routing. Changing it between invocations
/// creates a separate noctty instance namespace, so commands such as
/// `noctty +new-window` will only target processes launched with the same
/// `class` value.
///
/// The default is `io.github.amanthanvi.noctty`.
class: ?[:0]const u8 = null,

/// If `true`, noctty will prefer reusing an existing instance namespace and
/// opening a new window inside it.
///
/// If `false`, each new `noctty.exe` launch will prefer a dedicated process.
///
/// If `detect`, noctty assumes single-instance behavior unless the CLI
/// invocation clearly carries custom configuration that should not be inherited
/// by an already-running process.
///
/// The default value is `detect`. On the command line this wins over a
/// `single-instance` line in a file included with `config-file`, though that
/// file is read after the command line.
@"single-instance": GtkSingleInstance = GtkSingleInstance.default,

/// Deprecated compatibility setting retained for configuration parsing.
/// It has no effect in this Windows-only fork.
@"x11-instance-name": ?[:0]const u8 = null,

/// The directory to change to after starting the command.
///
/// This setting is secondary to the `window-inherit-working-directory`
/// setting. If a previous noctty terminal exists in the same process,
/// `window-inherit-working-directory` will take precedence. Otherwise, this
/// setting will be used. Typically, this setting is used only for the first
/// window.
///
/// In the Windows-only fork, the default is `inherit`. Startup forwarding and
/// `+new-window` IPC preserves the caller working directory unless an explicit
/// `--working-directory` or config value overrides it.
///
/// The value of this must be an absolute path, a path prefixed with `~/`
/// (the tilde will be expanded to the user's home directory), or
/// one of the special values below:
///
///   * `home` - The home directory of the executing user.
///
///   * `inherit` - The working directory of the launching process.
@"working-directory": ?WorkingDirectory = null,

/// Read `%USERPROFILE%\.ssh\config` read-only and list only its host aliases;
/// no keys or secrets are read. Up to 16 concrete, non-network `Include`
/// files one level deep are also scanned for host aliases; every other
/// keyword is ignored.
///
/// Activating an entry runs `ssh <alias>`, which applies that alias's own
/// configuration — including any `ProxyCommand` it specifies. Set this to
/// `false` to remove the SSH entries.
@"ssh-config-hosts": bool = true,

/// List the developer shells of each installed Visual Studio (2017 or later)
/// in the profile picker and the command palette, as Windows Terminal does:
/// "Developer Command Prompt for VS 18", which runs `VsDevCmd.bat`, and
/// "Developer PowerShell for VS 18", which runs `Enter-VsDevShell`. They are
/// listed after your own profiles and before the SSH hosts, start in your
/// home directory, and set up the tools for the architecture noctty runs on.
/// Their keys (for `default-profile`, `profile-order` and `profile-hidden`)
/// are `vs:<instance id>:cmd` and `vs:<instance id>:pwsh`; the instance id
/// survives Visual Studio updates.
///
/// Visual Studio is asked through its Setup Configuration API, which reads
/// what the Visual Studio Installer recorded; nothing is run to find it.
///
///   * `newest` - Every instance, with all but the newest hidden: the hidden
///     ones are not listed, but a saved session or `default-profile` that
///     names one still starts it.
///
///   * `all` - Every instance, listed.
///
///   * `none` - None, and Visual Studio is not asked.
@"visual-studio-profiles": VisualStudioProfiles = .newest,

/// Define a profile of your own: a named command the profile picker and the
/// command palette list next to the shells noctty detects (after the local
/// shells, before the SSH hosts), and that session restore brings back.
///
/// The value is `<id>: <command line>`. The id names the profile: 1 to 64
/// ASCII letters, digits, `.`, `_` or `-`, compared without case. It is how
/// a saved session or layout remembers the profile, so renaming the label
/// (`profile-name`) keeps it, while changing the id makes a new profile.
/// Some ids are taken because they already name a detected profile or a
/// word for one: `pwsh.exe`, `powershell.exe`, `cmd.exe`, `git-bash`,
/// `wsl-default`, `pwsh`, `powershell`, `powershell-7`, `powershell-core`,
/// `windows-powershell`, `ps`, `git`, `gitbash`, `cmd`, `command-prompt`,
/// `wsl`, `default-wsl`, `wsl-distro`, `distro`, `user`, `ssh` and `vs`.
///
/// The command line is a Windows command line, the same text as the Command
/// line of a Windows Terminal profile or a shortcut's Target: everything
/// after the id's `:` is used exactly as written, and nothing is unquoted or
/// unescaped. `%NAME%` is replaced by the value the shell would get without
/// this profile: Windows' variables with your `env` lines applied (a name
/// that is not set stays as written), so quote a path that holds a variable
/// which may expand to spaces. noctty starts the program with that line,
/// without a `cmd.exe /C` wrapper. When noctty has to change the arguments
/// (PowerShell shell integration, the WSL directory option, the UTF-8
/// preamble of a plain `cmd.exe`, `initial-command`), the changed arguments
/// are quoted again in the standard way. The `direct:` and `shell:` forms of
/// `command` are not accepted here.
///
///   * `profile-command = py312: cmd.exe`
///
/// `profile-command = <id>:`, with nothing after the colon, removes the
/// profile together with its other `profile-*` lines, including lines a file
/// read later adds for it; a later `profile-command` line for the id brings
/// it back with them, in its old place. `profile-command =` removes every
/// profile defined before it. Profiles are listed in the order of the first
/// `profile-command` line naming each id.
///
/// Settings' Profiles page edits the `profile-command`, `profile-name`,
/// `profile-working-directory` and `profile-env` lines of the file it saves
/// to, one field at a time: it changes the line that sets the field in place,
/// puts a field the file has no line for after its profile's last line (or,
/// for a profile the file has no line for, in a block of its own at the end
/// of the file), and removes a profile by
/// deleting its lines, or with `profile-command = <id>:` when something else
/// still names it (another file or the command line, `profile-order`,
/// `profile-hidden` or `default-profile`). Every other line stays as it is.
///
/// Only whole lines that start with `#` are comments, and a line can be at
/// most 4094 bytes long (a longer one is reported and skipped).
@"profile-command": ProfileMap.Command = .{},

/// The label of a profile defined by `profile-command`, as
/// `<id>: <label>`, in the picker and the palette. The id itself is shown
/// when no label is set. Quotes around the whole label are removed.
///
///   * `profile-name = py312: Python 3.12`
@"profile-name": ProfileMap.Name = .{},

/// Where a profile defined by `profile-command` starts, as `<id>: <value>`,
/// with the values `working-directory` takes: `home`, `inherit`, or a path
/// (`~/` is your home folder, `%NAME%` is expanded as in `profile-command`,
/// forward slashes work, and a folder with spaces needs no quotes). Without
/// it, a profile opened from the picker or the palette starts in the home
/// directory (for `wsl.exe`, the Linux home). `home` and a path also hold for
/// a split of the profile, unless `split-inherit-working-directory` gives it
/// the source pane's. `inherit` follows the usual rules instead
/// (`working-directory` and the `*-inherit-working-directory` settings). A
/// restored pane always returns to the directory it was in, and an elevated
/// window (`new_window_elevated:user:<id>`) starts in the directory of the
/// pane it was opened from.
///
///   * `profile-working-directory = py312: %USERPROFILE%\src`
@"profile-working-directory": ProfileMap.Text = .{},

/// One environment variable for a profile defined by `profile-command`, as
/// `<id>: KEY=VALUE`. Repeat it for more. Names are compared without case,
/// as Windows does: a later `Path=` replaces an earlier `PATH=`, and a
/// profile `PATH` replaces a `Path` set with `env`. `<id>: KEY=` takes back
/// this profile's `KEY` (one a shared file set, for example); it does not
/// remove a variable that `env` or Windows gives every shell. `<id>:` takes
/// back all of the profile's variables. `%NAME%` in a value is replaced as
/// in `profile-command`, by the value the shell would get without this
/// profile, so `profile-env = py: PATH=C:\Python312;%PATH%` puts a directory
/// in front of the search path, `env` lines included. A profile cannot use a
/// variable it sets itself. Like an `env` one, a profile `PATH` is the
/// shell's whole `PATH`: noctty's own folder is no longer put first, and
/// `%PATH%` holds it only if noctty's own `PATH` does (`GHOSTTY_BIN_DIR`
/// still names it). An elevated window of a profile defined in a config
/// file (`new_window_elevated:user:<id>`, or New Elevated Window from a
/// pane that runs it) names the profile and reads the same files, so these
/// variables are not on its command line. For a profile defined only by a
/// `--profile-command` option on noctty's command line, or given a variable
/// by a `--profile-env` option there, or when that command line has an
/// `--env` option, they are, and so they are for every profile when UAC runs
/// the elevated window as another account (a standard user entering an
/// administrator's credentials), which reads its own config files. A command
/// line is not private (process tools and process-creation auditing can show
/// it), so do not keep a secret in such a profile's variables.
@"profile-env": ProfileMap.Env = .{},

/// The profile a terminal runs when nothing else chose one, in place of the
/// automatic default (PowerShell 7, else Windows PowerShell, else Command
/// Prompt): the first window, a new tab, a new window, the quick terminal, a
/// split of a pane that runs no profile, and a restored pane whose profile no
/// longer exists. The value names a profile: the id of one defined with
/// `profile-command` (or `user:<id>`), a detected profile's key (`pwsh.exe`,
/// `powershell.exe`, `cmd.exe`, `git-bash`, `wsl-default`,
/// `wsl:<distribution>`, `ssh:<alias>`, `vs:<instance id>:cmd`,
/// `vs:<instance id>:pwsh`), `vs:newest:cmd` or `vs:newest:pwsh` for the
/// newest Visual Studio, or a short name (`pwsh`, `powershell`, `git`,
/// `cmd`, `wsl`). A distribution is always written `wsl:<distribution>`.
/// Labels are not references, because they can change.
///
/// The profile brings its command, its `profile-env` variables and its
/// `profile-working-directory`. Without a directory of its own it starts
/// where `working-directory` and the `*-inherit-working-directory` settings
/// say, as `command` does. A directory the launch asks for with
/// `--working-directory` (also on a second `noctty` that forwards to a
/// running one), or the directory `noctty +new-window` runs in, wins over the
/// profile's, except an SSH profile's; a second `noctty` that names none
/// opens in the profile's directory, as the first one did. The terminal
/// remembers the profile, so its splits and a restored session run it again,
/// and the profile picker opens on it until another profile is chosen there.
///
/// `command` wins when it is set. Set in a config file, that is reported as a
/// config problem, since this setting then does nothing; `--command` on the
/// command line wins without one. `initial-command` (`-e`) still runs in the
/// first window, and a restored pane or a profile chosen in the picker runs
/// its own profile. A value that names no profile that can start here is a
/// config problem, and the automatic default runs. Finding the profile
/// starts nothing: WSL is not asked for its distributions, and only a `vs:`
/// value asks Visual Studio's Setup Configuration for its installs. When
/// Setup Configuration does not answer, that is reported as its own problem
/// and the automatic default runs until the config is reloaded.
/// Safe mode does not read it. On the command line it also wins over a
/// `default-profile` line in a file included with `config-file`, and makes
/// an explicit launch, which starts without the saved session.
@"default-profile": ?[:0]const u8 = null,

/// A profile to list first in the profile picker and the command palette;
/// repeat it to list several, in that order. A value names profiles as
/// `default-profile` does, and a name such as `wsl` can name several. The
/// other profiles keep their order after them. When this is set,
/// `NOCTTY_WIN32_PROFILE_ORDER` is not used. `profile-order =` clears it. A
/// value that cannot name a profile (a typo, an id no `profile-command` line
/// defines, a comment after the value) is reported as a config problem; one
/// that names a shell this machine does not have (`wsl:docker-desktop`, an
/// `ssh:` host) is not, so a shared config loads quietly everywhere.
@"profile-order": RepeatableString = .{},

/// A profile to leave out of the profile picker, the command palette, the
/// taskbar jump list and the quick slots; repeat it for each one. A value
/// names profiles as `default-profile` does (`profile-hidden = wsl` hides the
/// default distribution and every other one). A hidden profile still runs
/// where something names it: `default-profile`, a restored session or
/// layout, `new_window_elevated:<key>`, a split of a pane that runs it. A
/// quick slot pinned to it keeps the pin but does not show it.
/// `profile-hidden =` clears it. Values are reported as `profile-order`'s
/// are.
@"profile-hidden": RepeatableString = .{},

/// Key bindings. The format is `trigger=action`. Duplicate triggers will
/// overwrite previously set values. The list of actions is available in
/// the documentation or using the `noctty +list-actions` command.
///
/// Trigger: `+`-separated list of keys and modifiers. Example: `ctrl+a`,
/// `ctrl+shift+b`, `up`.
///
/// If the key is a single Unicode codepoint, the trigger will match
/// any presses that produce that codepoint. These are impacted by
/// keyboard layouts. For example, `a` will match the `a` key on a
/// QWERTY keyboard, but will match the `q` key on a AZERTY keyboard
/// (assuming US physical layout).
///
/// For Unicode codepoints, matching is done by comparing the set of
/// modifiers with the unmodified codepoint. The unmodified codepoint is
/// sometimes called an "unshifted character" in other software, but all
/// modifiers are considered, not only shift. For example, `ctrl+a` will match
/// `a` but not `ctrl+shift+a` (which is `A` on a US keyboard).
///
/// Further, codepoint matching is case-insensitive and the unmodified
/// codepoint is always case folded for comparison. As a result,
/// `ctrl+A` configured will match when `ctrl+a` is pressed. Note that
/// this means some key combinations are impossible depending on keyboard
/// layout. For example, `ctrl+_` is impossible on a US keyboard because
/// `_` is `shift+-` and `ctrl+shift+-` is not equal to `ctrl+_` (because
/// the modifiers don't match!). More details on impossible key combinations
/// can be found at this excellent source written by Qt developers:
/// https://doc.qt.io/qt-6/qkeysequence.html#keyboard-layout-issues
///
/// Physical key codes can be specified by using any of the key codes
/// as specified by the [W3C specification](https://www.w3.org/TR/uievents-code/).
/// For example, `KeyA` will match the physical `a` key on a US standard
/// keyboard regardless of the keyboard layout. These are case-sensitive.
///
/// For aesthetic reasons, the w3c codes also support snake case. For
/// example, `key_a` is equivalent to `KeyA`. The only exceptions are
/// function keys, e.g. `F1` is `f1` (no underscore). This is a consequence
/// of our internal code using snake case but is purposely supported
/// and tested so it is safe to use. It allows an all-lowercase binding
/// which I find more aesthetically pleasing.
///
/// Function keys such as `insert`, `up`, `f5`, etc. are also specified
/// using the keys as specified by the previously linked W3C specification.
///
/// Physical keys always match with a higher priority than Unicode codepoints,
/// so if you specify both `a` and `KeyA`, the physical key will always be used
/// regardless of what order they are configured.
///
/// The special key `catch_all` can be used to match any key that is not
/// otherwise bound. This can be combined with modifiers, for example
/// `ctrl+catch_all` will match any key pressed with `ctrl` that is not
/// otherwise bound. When looking up a binding, Ghostty first tries to match
/// `catch_all` with modifiers. If no match is found and the event has
/// modifiers, it falls back to `catch_all` without modifiers.
///
/// Valid modifiers are `shift`, `ctrl` (alias: `control`), `alt` (alias: `opt`,
/// `option`), and `super` (alias: `cmd`, `command`). You may use the modifier
/// or the alias. When debugging keybinds, the non-aliased modifier will always
/// be used in output.
///
/// Note: The fn or "globe" key on keyboards are not supported as a
/// modifier. This is a limitation of the operating systems and GUI toolkits
/// that Ghostty uses.
///
/// Some additional notes for triggers:
///
///   * modifiers cannot repeat, `ctrl+ctrl+a` is invalid.
///
///   * modifiers and keys can be in any order, `shift+a+ctrl` is *weird*,
///     but valid.
///
///   * only a single key input is allowed, `ctrl+a+b` is invalid.
///
/// You may also specify multiple triggers separated by `>` to require a
/// sequence of triggers to activate the action. For example,
/// `ctrl+a>n=new_window` will only trigger the `new_window` action if the
/// user presses `ctrl+a` followed separately by `n`. In other software, this
/// is sometimes called a leader key, a key chord, a key table, etc. There
/// is no hardcoded limit on the number of parts in a sequence.
///
/// Warning: If you define a sequence as a CLI argument to `ghostty`,
/// you probably have to quote the keybind since `>` is a special character
/// in most shells. Example: ghostty --keybind='ctrl+a>n=new_window'
///
/// A trigger sequence has some special handling:
///
///   * Ghostty will wait an indefinite amount of time for the next key in
///     the sequence. There is no way to specify a timeout. The only way to
///     force the output of a prefix key is to assign another keybind to
///     specifically output that key (e.g. `ctrl+a>ctrl+a=text:foo`) or
///     press an unbound key which will send both keys to the program.
///
///   * If an unbound key is pressed during a sequence and a `catch_all`
///     binding exists that would `ignore` the input, the entire sequence
///     is dropped and nothing happens. Otherwise, the entire sequence is
///     encoded and sent to the running program as if no keybind existed.
///
///   * If a prefix in a sequence is previously bound, the sequence will
///     override the previous binding. For example, if `ctrl+a` is bound to
///     `new_window` and `ctrl+a>n` is bound to `new_tab`, pressing `ctrl+a`
///     will do nothing.
///
///   * Adding to the above, if a previously bound sequence prefix is
///     used in a new, non-sequence binding, the entire previously bound
///     sequence will be unbound. For example, if you bind `ctrl+a>n` and
///     `ctrl+a>t`, and then bind `ctrl+a` directly, both `ctrl+a>n` and
///     `ctrl+a>t` will become unbound.
///
///   * Trigger sequences are not allowed for `global:` or `all:`-prefixed
///     triggers. This is a limitation we could remove in the future.
///
/// Action is the action to take when the trigger is satisfied. It takes the
/// format `action` or `action:param`. The latter form is only valid if the
/// action requires a parameter.
///
///   * `ignore` - Do nothing, ignore the key input. This can be used to
///     black hole certain inputs to have no effect.
///
///   * `unbind` - Remove the binding. This makes it so the previous action
///     is removed, and the key will be sent through to the child command
///     if it is printable. Unbind will remove any matching trigger,
///     including `physical:`-prefixed triggers without specifying the
///     prefix.
///
///   * `csi:text` - Send a CSI sequence. e.g. `csi:A` sends "cursor up".
///
///   * `esc:text` - Send an escape sequence. e.g. `esc:d` deletes to the
///     end of the word to the right.
///
///   * `text:text` - Send a string. Uses Zig string literal syntax.
///     e.g. `text:\x15` sends Ctrl-U.
///
///   * All other actions can be found in the documentation or by using the
///     `noctty +list-actions` command.
///
/// Some notes for the action:
///
///   * The parameter is taken as-is after the `:`. Double quotes or
///     other mechanisms are included and NOT parsed. If you want to
///     send a string value that includes spaces, wrap the entire
///     trigger/action in double quotes. Example: `--keybind="up=csi:A B"`
///
/// There are some additional special values that can be specified for
/// keybind:
///
///   * `keybind=clear` will clear all set keybindings. Warning: this
///     removes ALL keybindings up to this point, including the default
///     keybindings.
///
/// The keybind trigger can be prefixed with some special values to change
/// the behavior of the keybind. These are:
///
///  * `all:`
///
///    Make the keybind apply to all terminal surfaces. By default,
///    keybinds only apply to the focused terminal surface. If this is true,
///    then the keybind will be sent to all terminal surfaces. This only
///    applies to actions that are surface-specific. For actions that
///    are already global (e.g. `quit`), this prefix has no effect.
///
///    Available since: 1.0.0
///
///  * `global:`
///
///    Make the keybind global. By default, keybinds only work within Ghostty
///    and under the right conditions (application focused, sometimes terminal
///    focused, etc.). If you want a keybind to work globally across your system
///    (e.g. even when Ghostty is not focused), specify this prefix.
///    This prefix implies `all:`.
///
///    In the Windows-only fork, this is implemented via Win32 `RegisterHotKey`
///    while the application is running. Bindings that Win32 can't express as
///    system-wide shortcuts are skipped.
///
///    Available since: 1.0.0
///
///  * `unconsumed:`
///
///    Do not consume the input. By default, a keybind will consume the input,
///    meaning that the associated encoding (if any) will not be sent to the
///    running program in the terminal. If you wish to send the encoded value
///    to the program, specify the `unconsumed:` prefix before the entire
///    keybind. For example: `unconsumed:ctrl+a=reload_config`. `global:` and
///    `all:`-prefixed keybinds will always consume the input regardless of
///    this setting. Since they are not associated with a specific terminal
///    surface, they're never encoded.
///
///    Available since: 1.0.0
///
///  * `performable:`
///
///    Only consume the input if the action is able to be performed.
///    For example, the `copy_to_clipboard` action will only consume the input
///    if there is a selection to copy. If there is no selection, Ghostty
///    behaves as if the keybind was not set. This has no effect with `global:`
///    or `all:`-prefixed keybinds. For key sequences, this will reset the
///    sequence if the action is not performable (acting identically to not
///    having a keybind set at all).
///
///    Performable keybinds will not appear as menu shortcuts in the
///    application menu. This is because the menu shortcuts force the
///    action to be performed regardless of the state of the terminal.
///    Performable keybinds will still work, they just won't appear as
///    a shortcut label in the menu.
///
///    Available since: 1.1.0
///
/// Keybind triggers are not unique per prefix combination. For example,
/// `ctrl+a` and `global:ctrl+a` are not two separate keybinds. The keybind
/// set later will overwrite the keybind set earlier. In this case, the
/// `global:` keybind will be used.
///
/// Multiple prefixes can be specified. For example,
/// `global:unconsumed:ctrl+a=reload_config` will make the keybind global
/// and not consume the input to reload the config.
///
/// Note: in the Windows-only fork, `global:` bindings are registered through
/// Win32 `RegisterHotKey` while the application is running. Triggers that
/// Win32 can't register system-wide remain loadable but are skipped.
///
/// ## Chained Actions
///
/// A keybind can have multiple actions by using the `chain` keyword for
/// subsequent actions. When a keybind is activated, all chained actions are
/// executed in order. The syntax is:
///
/// ```ini
/// keybind = ctrl+a=new_window
/// keybind = chain=goto_split:left
/// ```
///
/// This binds `ctrl+a` to first open a new window, then move focus to the
/// left split. Each `chain` entry appends an action to the most recently
/// defined keybind. You can chain as many actions as you want:
///
/// ```ini
/// keybind = ctrl+a=new_window
/// keybind = chain=goto_split:left
/// keybind = chain=toggle_fullscreen
/// ```
///
/// Chained actions cannot have prefixes like `global:` or `unconsumed:`.
/// The flags from the original keybind apply to the entire chain.
///
/// Chained actions work with key sequences as well. For example:
///
/// ```ini
/// keybind = ctrl+a>n=new_window
/// keybind = chain=goto_split:left
/// ````
///
/// Chains with key sequences apply to the most recent binding in the
/// sequence.
///
/// Chained keybinds are available since Ghostty 1.3.0.
///
/// ## Key Tables
///
/// You may also create a named set of keybindings known as a "key table."
/// A key table must be explicitly activated for the bindings to become
/// available. This can be used to implement features such as a
/// "copy mode", "vim mode", etc. Generically, this can implement modal
/// keyboard input.
///
/// Key tables are defined using the syntax `<table>/<binding>`. The
/// `<binding>` value is everything documented above for keybinds. The
/// `<table>` value is the name of the key table. Table names can contain
/// anything except `/`, `=`, `+`, and `>`. The characters `+` and `>` are
/// reserved for keybind syntax (modifier combinations and key sequences).
/// For example `foo/ctrl+a=new_window` defines a binding within a table
/// named `foo`.
///
/// Tables are activated and deactivated using the binding actions
/// `activate_key_table:<name>` and `deactivate_key_table`. Other table
/// related binding actions also exist; see the documentation for a full list.
/// These are the primary way to interact with key tables.
///
/// Binding lookup proceeds from the innermost table outward, so keybinds in
/// the default table remain available unless explicitly unbound in an inner
/// table.
///
/// A key table has some special syntax and handling:
///
///   * `<name>/` (with no binding) defines and clears a table, resetting all
///     of its keybinds and settings.
///
///   * You cannot activate a table that is already the innermost table; such
///     attempts are ignored. However, the same table can appear multiple times
///     in the stack as long as it is not innermost (e.g., `A -> B -> A -> B`
///     is valid, but `A -> B -> B` is not).
///
///   * A table can be activated in one-shot mode using
///     `activate_key_table_once:<name>`. A one-shot table is automatically
///     deactivated when any non-catch-all binding is invoked.
///
///   * Key sequences work within tables: `foo/ctrl+a>ctrl+b=new_window`.
///     If an invalid key is pressed, the sequence ends but the table remains
///     active.
///
///   * Chain actions work within tables, the `chain` keyword applies to
///     the most recently defined binding in the table. e.g. if you set
///     `table/ctrl+a=new_window` you can chain by using `chain=text:hello`.
///     Important: chain itself doesn't get prefixed with the table name,
///     since it applies to the most recent binding in any table.
///
///   * Prefixes like `global:` work within tables:
///     `foo/global:ctrl+a=new_window`.
///
/// Key tables are available since Ghostty 1.3.0.
keybind: Keybinds = .{},

/// Remap modifier keys within Ghostty. This allows you to swap or reassign
/// modifier keys at the application level without affecting system-wide
/// settings.
///
/// The format is `from=to` where both `from` and `to` are modifier key names.
/// You can use generic names like `ctrl`, `alt`, `shift`, `super` (macOS:
/// `cmd`/`command`) or sided names like `left_ctrl`, `right_alt`, etc.
///
/// This will NOT change keyboard layout or key encodings outside of Ghostty.
/// For example, on macOS, `option+a` may still produce `å` even if `option` is
/// remapped to `ctrl`. Desktop environments usually handle key layout long
/// before Ghostty receives the key events.
///
/// Example:
///
///     key-remap = ctrl=super
///     key-remap = left_control=right_alt
///
/// Important notes:
///
/// * This is a one-way remap. If you remap `ctrl=super`, then the physical
///   Ctrl key acts as Super, but the Super key remains Super.
///
/// * Remaps are not transitive. If you remap `ctrl=super` and `alt=ctrl`,
///   pressing Alt will produce Ctrl, NOT Super.
///
/// * This affects both keybind matching and terminal input encoding.
///   This does NOT impact keyboard layout or how keys are interpreted
///   prior to Ghostty receiving them. For example, `option+a` on macOS
///   may still produce `å` even if `option` is remapped to `ctrl`.
///
/// * Generic modifiers (e.g. `ctrl`) match both left and right physical keys.
///   Use sided names (e.g. `left_ctrl`) to remap only one side.
///
/// There are other edge case scenarios that may not behave as expected
/// but are working as intended the way this feature is designed:
///
/// * On macOS, bindings in the main menu will trigger before any remapping
///   is done. This is because macOS itself handles menu activation and
///   this happens before Ghostty receives the key event. To workaround
///   this, you should unbind the menu items and rebind them using your
///   desired modifier.
///
/// This configuration can be repeated to specify multiple remaps.
@"key-remap": KeyRemapSet = .empty,

/// Horizontal window padding. This applies padding between the terminal cells
/// and the left and right window borders. The value is in points, meaning that
/// it will be scaled appropriately for screen DPI.
///
/// If this value is set too large, the screen will render nothing, because the
/// grid will be completely squished by the padding. It is up to you as the user
/// to pick a reasonable value. If you pick an unreasonable value, a warning
/// will appear in the logs.
///
/// Changing this configuration at runtime will only affect new terminals, i.e.
/// new windows, tabs, etc.
///
/// To set a different left and right padding, specify two numerical values
/// separated by a comma. For example, `window-padding-x = 2,4` will set the
/// left padding to 2 and the right padding to 4. If you want to set both
/// paddings to the same value, you can use a single value. For example,
/// `window-padding-x = 2` will set both paddings to 2.
@"window-padding-x": WindowPadding = .{ .top_left = 2, .bottom_right = 2 },

/// Vertical window padding. This applies padding between the terminal cells and
/// the top and bottom window borders. The value is in points, meaning that it
/// will be scaled appropriately for screen DPI.
///
/// If this value is set too large, the screen will render nothing, because the
/// grid will be completely squished by the padding. It is up to you as the user
/// to pick a reasonable value. If you pick an unreasonable value, a warning
/// will appear in the logs.
///
/// Changing this configuration at runtime will only affect new terminals,
/// i.e. new windows, tabs, etc.
///
/// To set a different top and bottom padding, specify two numerical values
/// separated by a comma. For example, `window-padding-y = 2,4` will set the
/// top padding to 2 and the bottom padding to 4. If you want to set both
/// paddings to the same value, you can use a single value. For example,
/// `window-padding-y = 2` will set both paddings to 2.
@"window-padding-y": WindowPadding = .{ .top_left = 2, .bottom_right = 2 },

/// The viewport dimensions are usually not perfectly divisible by the cell
/// size. In this case, some extra padding on the end of a column and the bottom
/// of the final row may exist. If this is `true`, then this extra padding
/// is automatically balanced between all four edges to minimize imbalance on
/// one side. If this is `false`, the top left grid cell will always hug the
/// edge with zero padding other than what may be specified with the other
/// `window-padding` options.
///
/// If other `window-padding` fields are set and this is `true`, this will still
/// apply. The other padding is applied first and may affect how many grid cells
/// actually exist, and this is applied last in order to balance the padding
/// given a certain viewport size and grid cell size.
///
/// Valid values are:
///
/// * `false` - No balancing is applied.
/// * `true` - Balance the padding, but cap the top padding to avoid
///   excessive space above the first row. Any excess is shifted to the
///   bottom.
/// * `equal` - Balance the padding equally on all sides without any
///   top-padding cap. (Available since: 1.4.0)
@"window-padding-balance": WindowPaddingBalance = .false,

/// The color of the padding area of the window. Valid values are:
///
/// * `background` - The background color specified in `background`.
/// * `extend` - Extend the background color of the nearest grid cell.
/// * `extend-always` - Same as "extend" but always extends without applying
///   any of the heuristics that disable extending noted below.
///
/// The "extend" value will be disabled in certain scenarios. On primary
/// screen applications (e.g. not something like Neovim), the color will not
/// be extended vertically if any of the following are true:
///
/// * The nearest row has any cells that have the default background color.
///   The thinking is that in this case, the default background color looks
///   fine as a padding color.
/// * The nearest row is a prompt row (requires shell integration). The
///   thinking here is that prompts often contain powerline glyphs that
///   do not look good extended.
/// * The nearest row contains a perfect fit powerline character. These
///   don't look good extended.
@"window-padding-color": WindowPaddingColor = .background,

/// Synchronize rendering with the screen refresh rate. If true, this will
/// minimize tearing and align redraws with the screen but may cause input
/// latency. If false, this will maximize redraw frequency but may cause tearing,
/// and under heavy load may use more CPU and power.
///
/// This defaults to true because synchronized presentation is the safest
/// default for the Windows OpenGL path. If you want to minimize input
/// latency, set this to false with the usual tearing tradeoffs.
///
/// Changing this value at runtime will only affect new terminals.
@"window-vsync": bool = true,

/// Limit visible, unfocused terminal surfaces to this many rendered frames
/// per second while output remains active.
///
/// Focus is per surface, not per window: in a split, every pane except the
/// one with keyboard focus is "unfocused" even while visible, so a background
/// split tailing fast output is capped by this value. Raise it if you watch
/// live output side by side with your active pane.
///
/// Lower values reduce CPU, GPU, and power use at the cost of less fluid
/// background updates. Values below 1 are treated as 1, and from 125 up an
/// unfocused pane is limited no more than the focused one (only
/// `power-saver-rendering` then limits either). The default is `30`.
///
/// This can be changed at runtime and affects all open terminals.
@"unfocused-render-fps": u32 = 30,

/// Control whether power-saving render scheduling is enabled.
///
/// Valid values:
///
/// * `auto` - Enable power-saving behavior when Windows reports that Battery
///   Saver is active, or that Windows 11 Energy Saver is active (the latter
///   uses a GUID Microsoft still documents as prerelease, so it is
///   best-effort and inert on Windows builds that lack it).
/// * `on` - Always enable power-saving behavior.
/// * `off` - Never enable power-saving behavior.
///
/// The default is `auto`.
///
/// This can be changed at runtime and affects all open terminals.
@"power-saver-rendering": PowerSaverRendering = .auto,

/// If true, new windows will inherit the working directory of the
/// previously focused window. If no window was previously focused, the default
/// working directory will be used (the `working-directory` option).
@"window-inherit-working-directory": bool = true,

/// If true, new tabs will inherit the working directory of the
/// previously focused tab. If no tab was previously focused, the default
/// working directory will be used (the `working-directory` option).
@"tab-inherit-working-directory": bool = true,

/// If true, new split panes will inherit the working directory of the
/// previously focused split. If no split was previously focused, the default
/// working directory will be used (the `working-directory` option).
@"split-inherit-working-directory": bool = true,

/// If true, new windows and tabs will inherit the font size of the previously
/// focused window. If no window was previously focused, the default font size
/// will be used. If this is false, the default font size specified in the
/// configuration `font-size` will be used.
///
/// This has no effect in the Windows-only fork: a new window or tab starts
/// with the configured `font-size`.
@"window-inherit-font-size": bool = true,

/// Configure a preference for window decorations. This setting specifies
/// a _preference_; the actual OS, desktop environment, window manager, etc.
/// may override this preference. Ghostty will do its best to respect this
/// preference but it may not always be possible.
///
/// Valid values:
///
///  * `none`
///
///    All window decorations will be disabled. Titlebar, borders, etc. will
///    not be shown. On macOS, this will also disable tabs (enforced by the
///    system).
///
///  * `auto`
///
///    Automatically decide to use either client-side or server-side
///    decorations based on the detected preferences of the current OS and
///    desktop environment. This option usually makes Ghostty look the most
///    "native" for your desktop.
///
///  * `client`
///
///    Prefer client-side decorations.
///
///    Available since: 1.1.0
///
///  * `server`
///
///    Prefer server-side decorations. This is only relevant on Linux with GTK,
///    either on X11, or Wayland on a compositor that supports the
///    `org_kde_kwin_server_decoration` protocol (e.g. KDE Plasma, but almost
///    any non-GNOME desktop supports this protocol).
///
///    If `server` is set but the environment doesn't support server-side
///    decorations, client-side decorations will be used instead.
///
///    Available since: 1.1.0
///
/// The default value is `auto`.
///
/// For the sake of backwards compatibility and convenience, this setting also
/// accepts boolean true and false values. If set to `true`, this is equivalent
/// to `auto`. If set to `false`, this is equivalent to `none`.
/// This is convenient for users who live primarily on systems that don't
/// differentiate between client and server-side decorations (e.g. macOS and
/// Windows).
///
/// The "toggle_window_decorations" keybind action can be used to create
/// a keybinding to toggle this setting at runtime.
///
/// macOS: To hide the titlebar without removing the native window borders
///        or rounded corners, use `macos-titlebar-style = hidden` instead.
@"window-decoration": WindowDecoration = .auto,

/// The font that will be used for the application's window and tab titles.
///
/// If this setting is left unset, the system default font will be used.
///
/// Note: any font available on the system may be used, this font is not
/// required to be a fixed-width font.
@"window-title-font-family": ?[:0]const u8 = null,

/// The text that will be displayed in the subtitle of the window. Valid values:
///
///   * `false` - Disable the subtitle.
///   * `working-directory` - Set the subtitle to the working directory of the
///      surface.
///
/// Retained compatibility setting from the removed GTK runtime.
///
/// This has no effect in the Windows-only fork.
@"window-subtitle": WindowSubtitle = .false,

/// The theme to use for the windows. Valid values:
///
///   * `auto` - The same as `system` in the Windows-only fork. Upstream
///     Ghostty picks the theme from the configured terminal background color.
///   * `system` - Use the system theme.
///   * `light` - Use the light theme regardless of system theme.
///   * `dark` - Use the dark theme regardless of system theme.
///   * `ghostty` - Use the background and foreground colors specified in the
///     Ghostty configuration. In the Windows-only fork this currently maps to
///     the built-in dark window theme.
///
/// Supported in the Windows-only fork.
@"window-theme": WindowTheme = .auto,

/// Deprecated compatibility setting retained for configuration parsing.
/// It has no effect in this Windows-only fork.
///
/// It made the active tab's border and underline follow the Windows accent
/// color. The tab strip no longer uses an accent color: the active tab takes
/// the terminal's background instead, as in Windows Terminal, so nothing in
/// the window chrome follows the Windows accent. Existing configurations that
/// set it still load without an error.
@"accent-follow-system": bool = true,

/// The color space to use when interpreting terminal colors. "Terminal colors"
/// refers to colors specified in your configuration and colors produced by
/// direct-color SGR sequences.
///
/// Valid values:
///
///   * `srgb` - Interpret colors in the sRGB color space. This is the default.
///   * `display-p3` - Interpret colors in the Display P3 color space.
///
/// This has no effect in the Windows-only fork: colors are always sRGB.
@"window-colorspace": WindowColorspace = .srgb,

/// The initial window size. This size is in terminal grid cells by default.
/// Both values must be set to take effect. If only one value is set, it is
/// ignored.
///
/// We don't currently support specifying a size in pixels but a future change
/// can enable that. If this isn't specified, the app runtime will determine
/// some default size.
///
/// Note that the window manager may put limits on the size or override the
/// size. For example, a tiling window manager may force the window to be a
/// certain size to fit within the grid. There is nothing Ghostty will do about
/// this, but it will make an effort.
///
/// Sizes larger than the screen size will be clamped to the screen size.
/// This can be used to create a maximized-by-default window size.
///
/// This will not affect new tabs, splits, or other nested terminal elements.
/// This only affects the initial window size of any new window. Changing this
/// value will not affect the size of the window after it has been created. This
/// is only used for the initial size.
///
/// Windows smaller than 10 wide by 4 high are not allowed.
@"window-height": u32 = 0,
@"window-width": u32 = 0,

/// The starting window position. This position is in pixels and is relative
/// to the top-left corner of the primary monitor. Both values must be set to take
/// effect. If only one value is set, it is ignored.
///
/// Note that the window manager may put limits on the position or override
/// the position. For example, a tiling window manager may force the window
/// to be a certain position to fit within the grid. There is nothing Ghostty
/// will do about this, but it will make an effort.
///
/// Also note that negative values are also up to the operating system and
/// window manager. Some window managers may not allow windows to be placed
/// off-screen.
///
/// Invalid positions are runtime-specific, but generally the positions are
/// clamped to the nearest valid position.
///
/// Supported in the Windows-only fork when both coordinates are set.
@"window-position-x": ?i16 = null,
@"window-position-y": ?i16 = null,

/// Whether to enable saving and restoring window state. Window state includes
/// their position, size, tabs, splits, etc. Some window state requires shell
/// integration, such as preserving working directories. See `shell-integration`
/// for more information.
///
/// There are three valid values for this configuration:
///
///   * `default` will use the default system behavior.
///
///   * `never` will never save window state.
///
///   * `always` will save window state on exit and at the Windows checkpoints
///     described below.
///
/// If you change this value to `never` while Ghostty is not running, the next
/// Ghostty launch will NOT restore the window state.
///
/// If you change this value to `default` while Ghostty is not running and the
/// previous exit saved state, the next Ghostty launch may still restore the
/// previous state if the runtime keeps compatibility files around.
///
/// Enabling this while Ghostty is not running cannot recover a previous
/// session that was never saved while this setting was enabled.
///
/// The default value is `default`.
///
/// On Windows the session's owning process saves as the session ends (the
/// last window going, however it goes: its close, its last tab or pane, its
/// last shell exiting; or a quit, which saves every window it closes), at
/// sign-out or shutdown, when the display configuration changes, and one
/// second after a burst of window, tab or pane structural changes settles.
/// The next launch restores what was open when the session ended; undo
/// history is not saved, and no save deletes the file. One exception: a
/// session restored at startup that nothing used (no input reached a running
/// program, and no tab, pane, window or quick terminal was opened) and
/// whose programs all ended by themselves is not saved back, since it would
/// open and close again at every launch. Its saved file is renamed to
/// `session-state.json.restore-ended` instead (up to five copies), and the
/// next launch starts fresh. With all five names taken, the file is left in
/// place and the next launch restores it again.
/// Checkpoints use the same ownership and privacy rules as the save when the
/// last window goes and never run during startup restore. The practical
/// window/session shape includes:
/// host window rectangle/state plus tab, split, profile, working-directory,
/// and explicit title metadata. Child process state is not restored. The
/// opt-in `window-save-state-scrollback` setting can additionally restore a
/// bounded plain-text snapshot of each pane. Quick-terminal tabs/splits are
/// not saved; the quick terminal is recreated from current quick-terminal
/// configuration the next time it is toggled.
@"window-save-state": WindowSaveState = .default,

/// The requested maximum number of plain-text screen and scrollback lines to
/// persist for each pane when `window-save-state` is active. The default `0`
/// disables pane snapshots because terminal output becomes data at rest and may
/// contain secrets. Values above 10,000 are clamped to 10,000. Actual captures
/// may contain fewer lines: all panes share a 512 KiB encoded snapshot budget,
/// each pane is conservatively pre-limited using its current width, and a single
/// line may not exceed 16 KiB.
///
/// Colors and styles are not persisted. After `toggle_secure_input` engages
/// the sensitive-input indicator for a pane, that pane is excluded from
/// snapshots for the rest of the session, even if the indicator is later
/// turned off.
@"window-save-state-scrollback": u32 = 0,

/// Resize the window in discrete increments of the focused surface's cell size.
/// If this is disabled, surfaces are resized in pixel increments. This is
/// retained as a compatibility setting in the Windows-only fork and currently
/// has no effect.
@"window-step-resize": bool = false,

/// The position where new tabs are created. Valid values:
///
///   * `current` - Insert the new tab after the currently focused tab,
///     or at the end if there are no focused tabs.
///
///   * `end` - Insert the new tab at the end of the tab list.
@"window-new-tab-position": WindowNewTabPosition = .current,

/// Whether to show the tab bar.
///
/// Valid values:
///
///  - `always`
///
///    Always display the tab bar, even when there's only one tab.
///
///    Available since: 1.2.0
///
///  - `auto` *(default)*
///
///    Automatically show and hide the tab bar. The tab bar is only
///    shown when there are two or more tabs present.
///
///  - `never`
///
///    Never show the tab bar. Tabs are only accessible via the tab
///    overview or by keybind actions.
///
/// Supported in the Windows-only fork.
@"window-show-tab-bar": WindowShowTabBar = .auto,

/// Background color for the window titlebar. This only takes effect if
/// `window-theme` is set to `ghostty`.
/// On Windows, a custom value can differ from the tab fill and produce a
/// two-tone integrated titlebar strip.
///
/// Supported in the Windows-only fork when `window-theme=ghostty`.
///
/// Specified as either hex (`#RRGGBB` or `RRGGBB`) or a named X11 color.
@"window-titlebar-background": ?Color = null,

/// Foreground color for the window titlebar. This only takes effect if
/// `window-theme` is set to `ghostty`.
///
/// Supported in the Windows-only fork when `window-theme=ghostty`.
///
/// Specified as either hex (`#RRGGBB` or `RRGGBB`) or a named X11 color.
@"window-titlebar-foreground": ?Color = null,

/// Compatibility setting from upstream Ghostty's macOS and GTK apps, where it
/// controls when drag handles are shown over splits. Valid values are
/// `always`, `auto` and `never`.
///
/// This has no effect in the Windows-only fork.
@"drag-handle": DragHandle = .auto,

/// This controls when resize overlays are shown. Resize overlays are a
/// transient popup that shows the size of the terminal while the surfaces are
/// being resized. The possible options are:
///
///   * `always` - Always show resize overlays.
///   * `never` - Never show resize overlays.
///   * `after-first` - The resize overlay will not appear when the surface
///                     is first created, but will show up if the surface is
///                     subsequently resized.
///
/// The default is `after-first`.
///
/// This has no effect in the Windows-only fork.
@"resize-overlay": ResizeOverlay = .@"after-first",

/// If resize overlays are enabled, this controls the position of the overlay.
/// The possible options are:
///
///   * `center`
///   * `top-left`
///   * `top-center`
///   * `top-right`
///   * `bottom-left`
///   * `bottom-center`
///   * `bottom-right`
///
/// The default is `center`.
///
/// This has no effect in the Windows-only fork.
@"resize-overlay-position": ResizeOverlayPosition = .center,

/// If resize overlays are enabled, this controls how long the overlay is
/// visible on the screen before it is hidden. The default is ¾ of a second or
/// 750 ms.
///
/// The duration is specified as a series of numbers followed by time units.
/// Whitespace is allowed between numbers and units. Each number and unit will
/// be added together to form the total duration.
///
/// The allowed time units are as follows:
///
///   * `y` - 365 SI days, or 8760 hours, or 31536000 seconds. No adjustments
///     are made for leap years or leap seconds.
///   * `d` - one SI day, or 86400 seconds.
///   * `h` - one hour, or 3600 seconds.
///   * `m` - one minute, or 60 seconds.
///   * `s` - one second.
///   * `ms` - one millisecond, or 0.001 second.
///   * `us` or `µs` - one microsecond, or 0.000001 second.
///   * `ns` - one nanosecond, or 0.000000001 second.
///
/// Examples:
///   * `1h30m`
///   * `45s`
///
/// Units can be repeated and will be added together. This means that
/// `1h1h` is equivalent to `2h`. This is confusing and should be avoided.
/// A future update may disallow this.
///
/// The maximum value is `584y 49w 23h 34m 33s 709ms 551µs 615ns`. Any
/// value larger than this will be clamped to the maximum value.
///
/// This has no effect in the Windows-only fork.
///
/// Available since 1.0.0
@"resize-overlay-duration": Duration = .{ .duration = 750 * std.time.ns_per_ms },

/// If true, when there are multiple split panes, the mouse selects the pane
/// that is focused. This only applies to the currently focused window; e.g.
/// mousing over a split in an unfocused window will not focus that split
/// and bring the window to front.
///
/// Default is false.
///
/// This has no effect in the Windows-only fork.
@"focus-follows-mouse": bool = false,

/// Whether to allow programs running in the terminal to read/write to the
/// system clipboard (OSC 52, for googling). The default is to allow clipboard
/// reading after prompting the user and allow writing unconditionally.
///
/// Valid values are:
///
///   * `ask`
///   * `allow`
///   * `deny`
///
/// On Windows, `ask` shows a prompt of its own that names the tab the
/// request came from. It opens with Cancel focused, and Allow works only
/// half a second after the prompt opened and after the last key it
/// received, so keys you were typing when it appeared cannot approve it.
/// A program's request never replaces a prompt, or the command palette,
/// search or a rename, that is already open: it is declined instead.
/// Explicitly choosing Cancel (including Escape) for a read sends an empty
/// OSC 52 response with the requested selection. Configured `deny` stays
/// silent, as does a prompt dismissed by displacement or tab teardown.
///
@"clipboard-read": ClipboardAccess = .ask,
@"clipboard-write": ClipboardAccess = .allow,

/// The maximum size in bytes of a single clipboard write by a program
/// running in the terminal via the Kitty clipboard protocol (OSC 5522).
/// This doesn't apply to OSC 52, which is limited by the maximum length
/// of an escape sequence hardcoded into Ghostty for now.
///
/// Data beyond the limit fails the entire write with an `EFBIG` status,
/// discards the transaction, and leaves the clipboard untouched. Later
/// write-related packets are ignored until a new write begins.
///
/// The data is buffered in memory while the write is in progress, so
/// this limit bounds how much memory a program can make Ghostty
/// allocate per write. A future improvement will attempt to spool large
/// writes to disk.
///
/// The default is 64 MiB, the minimum a conforming implementation must
/// accept. Set this to `unlimited` to remove the limit, allowing writes
/// bounded only by available memory. A value of `0` rejects every non-empty
/// write. To reject clipboard writes entirely, use `clipboard-write = deny`
/// instead.
///
/// This can be changed at runtime and applies to writes that begin
/// after the change.
///
/// This has no effect on Windows: it bounds Kitty clipboard protocol
/// (OSC 5522) writes, which the Windows-only fork leaves off.
///
/// Available since: 1.4.0
@"clipboard-write-limit-bytes": Limit(usize, 64 * 1024 * 1024) = .default,

/// Trims trailing whitespace on data that is copied to the clipboard. This does
/// not affect data sent to the clipboard via `clipboard-write`. This only
/// applies to trailing whitespace on lines that have other characters.
/// Completely blank lines always have their whitespace trimmed.
@"clipboard-trim-trailing-spaces": bool = true,

/// Require confirmation before pasting text that appears unsafe. This helps
/// prevent a "copy/paste attack" where a user may accidentally execute unsafe
/// commands by pasting text with newlines or carriage returns.
@"clipboard-paste-protection": bool = true,

/// If true, bracketed pastes will be considered safe. By default, bracketed
/// pastes are considered safe. "Bracketed" pastes are pastes while the running
/// program has bracketed paste mode enabled (a setting set by the running
/// program, not the terminal emulator).
@"clipboard-paste-bracketed-safe": bool = true,

/// Enables or disabled title reporting (CSI 21 t). This escape sequence
/// allows the running program to query the terminal title. This is a common
/// security issue and is disabled by default.
///
/// Warning: This can expose sensitive information at best and enable
/// arbitrary code execution at worst (with a maliciously crafted title
/// and a minor amount of user interaction).
///
/// Available since: 1.0.1
@"title-report": bool = false,

/// The total amount of bytes that can be used for image data (e.g. the Kitty
/// image protocol) per terminal screen. The maximum value is 4,294,967,295
/// (4GiB). The default is 320MB. If this is set to zero, then all image
/// protocols will be disabled.
///
/// This value is separate for primary and alternate screens so the effective
/// limit per surface is double.
@"image-storage-limit": u32 = 320 * 1000 * 1000,

/// Whether to automatically copy selected text to the clipboard.
///
/// Valid values:
///
/// * `none` - Do not copy selected text automatically.
///
/// * `primary` - Copy to the selection clipboard only. Windows has no
///   selection clipboard, so on Windows this copies nothing.
///   (Available since: 1.4.0)
///
/// * `clipboard` - Copy text to the system clipboard only.
///
/// * `both` - Copy to the system clipboard and to the selection clipboard
///   where it is supported. On Windows this is the same as `clipboard`.
///   (Available since: 1.4.0)
///
/// For backward compatibility, a value of `true` is the same as `clipboard`
/// on Windows (`primary` on Linux), and `false` is an alias for `none`.
///
/// Middle-click paste (see `middle-click-action`) remains enabled even if
/// this is `none`. Windows has no selection clipboard, so on Windows it
/// reads the system clipboard.
///
/// The default value is `none` on Windows (`primary` on Linux).
@"copy-on-select": CopyOnSelect = switch (builtin.target.os.tag) {
    .linux => .primary,
    else => .none,
},

/// The action to take when the user right-clicks on the terminal surface.
///
/// Valid values:
///   * `context-menu` - Show the context menu.
///   * `paste` - Paste the contents of the clipboard.
///   * `copy` - Copy the selected text to the clipboard.
///   * `copy-or-paste` - If there is a selection, copy the selected text to
///      the clipboard; otherwise, paste the contents of the clipboard.
///   * `ignore` - Do nothing, ignore the right-click.
///
/// The default value is `context-menu`.
@"right-click-action": RightClickAction = .@"context-menu",

/// The action to take when the user middle-clicks on the terminal surface.
///
/// Valid values:
///   * `primary-paste` - Paste from the selection clipboard on Linux.
///      Does nothing on macOS. On Windows, `primary-paste` pastes from the
///      system clipboard.
///   * `clipboard-paste` - Paste from the system clipboard.
///   * `ignore` - Do nothing, ignore the middle click.
///
/// The default value is `primary-paste`.
@"middle-click-action": MiddleClickAction = .@"primary-paste",

/// The time in milliseconds between clicks to consider a click a repeat
/// (double, triple, etc.) or an entirely new single click. A value of zero will
/// use a platform-specific default. The default on macOS is determined by the
/// OS settings. On every other platform it is 500ms.
@"click-repeat-interval": u32 = 0,

/// Additional configuration files to read. This configuration can be repeated
/// to read multiple configuration files. Configuration files themselves can
/// load more configuration files. Paths are relative to the file containing the
/// `config-file` directive. For command-line arguments, paths are relative to
/// the current working directory.
///
/// Prepend a ? character to the file path to suppress errors if the file does
/// not exist. If you want to include a file that begins with a literal ?
/// character, surround the file path in double quotes (").
///
/// Cycles are not allowed. If a cycle is detected, an error will be logged and
/// the configuration file will be ignored.
///
/// Configuration files are loaded after the configuration they're defined
/// within in the order they're defined. **THIS IS A VERY SUBTLE BUT IMPORTANT
/// POINT.** To put it another way: configuration files do not take effect
/// until after the entire configuration is loaded. For example, in the
/// configuration below:
///
/// ```
/// config-file = "foo"
/// a = 1
/// ```
///
/// If "foo" contains `a = 2`, the final value of `a` will be 2, because
/// `foo` is loaded after the configuration file that configures the
/// nested `config-file` value.
@"config-file": RepeatablePath = .{},

/// When this is true, the default configuration file paths will be loaded.
/// The default configuration file is `%LOCALAPPDATA%\noctty\config.ghostty`,
/// or `$XDG_CONFIG_HOME/noctty/config.ghostty` if `XDG_CONFIG_HOME` is set. In
/// portable mode it is the `config.ghostty` beside `noctty.exe`.
///
/// If this is false, the default configuration paths will not be loaded.
/// This is targeted directly at using Ghostty from the CLI in a way
/// that minimizes external effects.
///
/// This is a CLI-only configuration. Setting this in a configuration file
/// will have no effect. It is not an error, but it will not do anything.
/// This configuration can only be set via CLI arguments.
@"config-default-files": bool = true,

/// Confirms that a surface should be closed before closing it.
///
/// This defaults to `true`. If set to `false`, surfaces will close without
/// any confirmation. This can also be set to `always`, which will always
/// confirm closing a surface, even if shell integration says a process isn't
/// running.
///
/// Closing a window, quitting, `close_all_windows` and `close_tab:other` or
/// `close_tab:right` ask once for all the surfaces they would close.
/// `close_tab:this` does not ask, because `undo` can bring the tab back
/// until `undo-timeout` runs out; with `undo-timeout = 0` it cannot, so
/// `close_tab:this` asks like the others.
@"confirm-close-surface": ConfirmCloseSurface = .true,

/// Whether or not to quit after the last surface is closed.
///
/// The default value is `true` in the Windows-only fork so closing the
/// last terminal window tears down the process instead of leaving a
/// background instance alive and locking the executable.
@"quit-after-last-window-closed": bool = true,

/// Controls how long Ghostty will stay running after the last open surface has
/// been closed. This only has an effect if `quit-after-last-window-closed` is
/// also set to `true`.
///
/// The minimum value for this configuration is `1s`. Any values lower than
/// this will be clamped to `1s`.
///
/// The duration is specified as a series of numbers followed by time units.
/// Whitespace is allowed between numbers and units. Each number and unit will
/// be added together to form the total duration.
///
/// The allowed time units are as follows:
///
///   * `y` - 365 SI days, or 8760 hours, or 31536000 seconds. No adjustments
///     are made for leap years or leap seconds.
///   * `d` - one SI day, or 86400 seconds.
///   * `h` - one hour, or 3600 seconds.
///   * `m` - one minute, or 60 seconds.
///   * `s` - one second.
///   * `ms` - one millisecond, or 0.001 second.
///   * `us` or `µs` - one microsecond, or 0.000001 second.
///   * `ns` - one nanosecond, or 0.000000001 second.
///
/// Examples:
///   * `1h30m`
///   * `45s`
///
/// Units can be repeated and will be added together. This means that
/// `1h1h` is equivalent to `2h`. This is confusing and should be avoided.
/// A future update may disallow this.
///
/// The maximum value is `584y 49w 23h 34m 33s 709ms 551µs 615ns`. Any
/// value larger than this will be clamped to the maximum value.
///
/// By default `quit-after-last-window-closed-delay` is unset and
/// Ghostty will quit immediately after the last window is closed if
/// `quit-after-last-window-closed` is `true`.
///
/// Retained compatibility setting from Linux-specific runtime behavior.
///
/// The Windows-only fork now applies this delay before quitting after the last
/// window closes.
@"quit-after-last-window-closed-delay": ?Duration = null,

/// This controls whether an initial window is created when Ghostty
/// is run. Note that if `quit-after-last-window-closed` is `true` and
/// `quit-after-last-window-closed-delay` is set, setting `initial-window` to
/// `false` will mean that Ghostty will quit after the configured delay if no
/// window is ever created.
@"initial-window": bool = true,

/// Materialize a saved Windows layout instead of creating the ordinary
/// initial window, for example `noctty --launch-layout=<name>` or
/// `noctty +new-window --launch-layout=<name>`.
///
/// This is a CLI-only configuration and it is one-shot. Setting it in a
/// configuration file has no effect (it is not an error, but the value is
/// discarded with a warning), because a configuration file is read on every
/// start and the layout would then replay on each launch instead of when the
/// user asks for it. It is also cleared after it is honored, so a later
/// ordinary new window and a configuration reload never replay it.
@"launch-layout": ?[]const u8 = null,

/// The duration that undo operations remain available. After this
/// time, the operation will be removed from the undo stack and
/// cannot be undone.
///
/// The default value is 5 seconds.
///
/// This timeout applies per operation, meaning that if you perform
/// multiple operations, each operation will have its own timeout.
/// New operations do not reset the timeout of previous operations.
///
/// A timeout of zero will effectively disable undo operations. It is
/// not possible to set an infinite timeout, but you can set a very
/// large timeout to effectively disable the timeout (on the order of years).
/// This is highly discouraged, as it will cause the undo stack to grow
/// indefinitely, memory usage to grow unbounded, and terminal sessions
/// to never actually quit.
///
/// The duration is specified as a series of numbers followed by time units.
/// Whitespace is allowed between numbers and units. Each number and unit will
/// be added together to form the total duration.
///
/// The allowed time units are as follows:
///
///   * `y` - 365 SI days, or 8760 hours, or 31536000 seconds. No adjustments
///     are made for leap years or leap seconds.
///   * `d` - one SI day, or 86400 seconds.
///   * `h` - one hour, or 3600 seconds.
///   * `m` - one minute, or 60 seconds.
///   * `s` - one second.
///   * `ms` - one millisecond, or 0.001 second.
///   * `us` or `µs` - one microsecond, or 0.000001 second.
///   * `ns` - one nanosecond, or 0.000000001 second.
///
/// Examples:
///   * `1h30m`
///   * `45s`
///
/// Units can be repeated and will be added together. This means that
/// `1h1h` is equivalent to `2h`. This is confusing and should be avoided.
/// A future update may disallow this.
///
/// Available since: 1.2.0
@"undo-timeout": Duration = .{ .duration = 5 * std.time.ns_per_s },

/// The position of the "quick" terminal window. To learn more about the
/// quick terminal, see the documentation for the `toggle_quick_terminal`
/// binding action.
///
/// Valid values are:
///
///   * `top` - Terminal appears at the top of the screen.
///   * `bottom` - Terminal appears at the bottom of the screen.
///   * `left` - Terminal appears at the left of the screen.
///   * `right` - Terminal appears at the right of the screen.
///   * `center` - Terminal appears at the center of the screen.
///
/// On macOS, changing this configuration requires restarting Ghostty
/// completely.
///
/// Note: There is no default keybind for toggling the quick terminal.
/// To enable this feature, bind the `toggle_quick_terminal` action to a key.
@"quick-terminal-position": QuickTerminalPosition = .top,

/// The size of the quick terminal.
///
/// The size can be specified either as a percentage of the screen dimensions
/// (height/width), or as an absolute size in pixels. Percentage values are
/// suffixed with `%` (e.g. `20%`) while pixel values are suffixed with `px`
/// (e.g. `300px`). A bare value without a suffix is a config error.
///
/// When only one size is specified, the size parameter affects the size of
/// the quick terminal on its *primary axis*, which depends on its position:
/// height for quick terminals placed on the top or bottom, and width for left
/// or right. The primary axis of a centered quick terminal depends on the
/// monitor's orientation: height when on a landscape monitor, and width when
/// on a portrait monitor.
///
/// The *secondary axis* would be maximized for non-center positioned
/// quick terminals unless another size parameter is specified, separated
/// from the first by a comma (`,`). Percentage and pixel sizes can be mixed
/// together: for instance, a size of `50%,500px` for a top-positioned quick
/// terminal would be half a screen tall, and 500 pixels wide.
///
/// Available since: 1.2.0
@"quick-terminal-size": QuickTerminalSize = .{},

/// The layer of the quick terminal window. The higher the layer,
/// the more windows the quick terminal may conceal.
///
/// Valid values are:
///
///  * `overlay`
///
///    The quick terminal appears in front of all windows.
///
///  * `top` (default)
///
///    The quick terminal appears in front of normal windows but behind
///    fullscreen overlays like lock screens.
///
///  * `bottom`
///
///    The quick terminal appears behind normal windows but in front of
///    wallpapers and other windows in the background layer.
///
///  * `background`
///
///    The quick terminal appears behind all windows.
///
/// Retained compatibility setting from the removed GTK runtime.
///
/// This has no effect in the Windows-only fork.
@"gtk-quick-terminal-layer": QuickTerminalLayer = .top,
/// The namespace for the quick terminal window.
///
/// This is an identifier that is used by the Wayland compositor and/or
/// scripts to determine the type of layer surfaces and to possibly apply
/// unique effects.
///
/// Retained compatibility setting from the removed GTK runtime.
///
/// This has no effect in the Windows-only fork.
@"gtk-quick-terminal-namespace": [:0]const u8 = "ghostty-quick-terminal",

/// The screen where the quick terminal should show up.
///
/// Valid values are:
///
///  * `main` - The screen that the operating system recommends as the main
///    screen.
///
///  * `mouse` - The screen that the mouse is currently hovered over.
///
///  * `all` - The combined work area spanning all connected screens.
///
/// The default value is `main`.
@"quick-terminal-screen": QuickTerminalScreen = .main,

/// Duration (in seconds) of the quick terminal enter and exit animation.
/// Set it to 0 to disable animation completely. This can be changed at
/// runtime.
@"quick-terminal-animation-duration": f64 = 0.2,

/// Automatically hide the quick terminal when focus shifts to another window.
/// Set it to false for the quick terminal to remain open even when it loses focus.
///
/// The default value is `false` in the Windows-only fork.
@"quick-terminal-autohide": bool = false,

/// This configuration option determines the behavior of the quick terminal
/// when switching between virtual desktops.
///
/// Valid values are:
///
///  * `move` - When switching to another space, the quick terminal will
///    also moved to the current space.
///
///  * `remain` - The quick terminal will stay only in the space where it
///    was originally opened and will not follow when switching to another
///    space.
///
/// The default value is `move`.
///
/// Retained compatibility setting from platform-specific quick terminal
/// behavior.
///
/// This currently has no effect in the Windows-only fork.
@"quick-terminal-space-behavior": QuickTerminalSpaceBehavior = .move,

/// Determines under which circumstances that the quick terminal should receive
/// keyboard input.
///
/// > [!NOTE]
/// > The exact behavior of each option may differ significantly across
/// > compositors -- experiment with them on your system to find one that
/// > suits your liking!
///
/// Valid values are:
///
///  * `none`
///
///    The quick terminal will not receive any keyboard input.
///
///  * `on-demand` (default)
///
///    The quick terminal would only receive keyboard input when it is focused.
///
///  * `exclusive`
///
///    The quick terminal will always receive keyboard input, even when another
///    window is currently focused.
///
/// Retained compatibility setting from platform-specific quick terminal
/// behavior.
///
/// On Windows, `none` shows the quick terminal without activating it,
/// `on-demand` activates it, and `exclusive` falls back to activated
/// focused input because global keyboard capture is unsupported.
@"quick-terminal-keyboard-interactivity": QuickTerminalKeyboardInteractivity = .@"on-demand",

/// Whether to enable shell integration auto-injection or not. Shell integration
/// greatly enhances the terminal experience by enabling a number of features:
///
///   * Working directory reporting so new tabs, splits inherit the
///     previous terminal's working directory.
///
///   * Prompt marking that enables the "jump_to_prompt" keybinding.
///
///   * If you're sitting at a prompt, closing a terminal will not ask
///     for confirmation.
///
///   * Resizing the window with a complex prompt usually paints much
///     better.
///
/// Allowable values are:
///
///   * `none` - Do not do any automatic injection. You can still manually
///     configure your shell to enable the integration.
///
///   * `detect` - Detect the shell based on the filename. On Windows this
///     includes `pwsh(.exe)` and `powershell(.exe)` for interactive shell
///     launches.
///
///   * `bash`, `elvish`, `fish`, `nushell`, `zsh` - Use this specific shell injection scheme.
///
/// The default value is `detect`.
@"shell-integration": ShellIntegration = .detect,

/// Shell integration features to enable. These require our shell integration
/// to be loaded, either automatically via shell-integration or manually.
///
/// The format of this is a list of features to enable separated by commas. If
/// you prefix a feature with `no-` then it is disabled. If you omit a feature,
/// its default value is used, so you must explicitly disable features you don't
/// want. You can also use `true` or `false` to turn all features on or off.
///
/// Example: `cursor`, `no-cursor`, `sudo`, `no-sudo`, `title`, `no-title`
///
/// Available features:
///
///   * `cursor` - Set the cursor to a bar at the prompt.
///
///   * `sudo` - Set sudo wrapper to preserve terminfo.
///
///   * `title` - Set the window title via shell integration.
///
///   * `ssh-env` - Enable SSH environment variable compatibility. Automatically
///     converts TERM from `xterm-ghostty` to `xterm-256color` when connecting to
///     remote hosts and propagates COLORTERM, TERM_PROGRAM, and TERM_PROGRAM_VERSION.
///     Whether or not these variables will be accepted by the remote host(s) will
///     depend on whether or not the variables are allowed in their sshd_config.
///     (Available since: 1.2.0)
///
///   * `ssh-terminfo` - Enable automatic terminfo installation on remote hosts.
///     Attempts to install noctty's terminfo entry using `infocmp` and `tic` on
///     local cache misses. Requires `infocmp` to be available locally and `tic`
///     to be available on remote hosts. Successful installations are cached
///     locally to avoid repeat installations.
///     If desired, the `+ssh-cache` CLI action can be used to manage the installation
///     cache manually using various arguments.
///     (Available since: 1.2.0)
///
///   * `path` - Add noctty's binary directory to PATH. This ensures the `noctty`
///     command is available in the shell even if shell init scripts reset PATH.
///     This is particularly useful on macOS where PATH is often overridden by
///     system scripts. The directory is only added if not already present.
///
/// SSH features work independently and can be combined for optimal experience:
/// when both `ssh-env` and `ssh-terminfo` are enabled, noctty will install its
/// terminfo on remote hosts and use `xterm-ghostty` as TERM, falling back to
/// `xterm-256color` with environment variables if terminfo installation fails.
@"shell-integration-features": ShellIntegrationFeatures = .{},

/// Custom entries into the command palette.
///
/// Each entry requires the title, the corresponding action, and an optional
/// description. Each field should be prefixed with the field name, a colon
/// (`:`), and then the specified value. The syntax for actions is identical
/// to the one for keybind actions. Whitespace in between fields is ignored.
///
/// If you need to embed commas or any other special characters in the values,
/// enclose the value in double quotes and it will be interpreted as a Zig
/// string literal. This is also useful for including whitespace at the
/// beginning or the end of a value. See the
/// [Zig documentation](https://ziglang.org/documentation/master/#Escape-Sequences)
/// for more information on string literals. Note that multiline string literals
/// are not supported.
///
/// Double quotes can not be used around the field names.
///
/// ```ini
/// command-palette-entry = title:Reset Font Style, action:csi:0m
/// command-palette-entry = title:Crash on Main Thread,description:Causes a crash on the main (UI) thread.,action:crash:main
/// command-palette-entry = title:Focus Split: Right,description:"Focus the split to the right, if it exists.",action:goto_split:right
/// command-palette-entry = title:"noctty",description:"Add a little noctty to your terminal.",action:"text:\xf0\x9f\x91\xbb"
/// ```
///
/// There are some additional special values that can be specified for
/// command-palette-entry:
///
///   * `command-palette-entry=clear` will clear all command entries. Warning: this
///     removes ALL entries up to this point, including the default
///     entries. Available since: 1.4.0
///
/// By default, the command palette is preloaded with most actions that might
/// be useful in an interactive setting yet do not have easily accessible or
/// memorizable shortcuts. The default entries can be restored by setting this
/// setting to an empty value:
///
/// ```ini
/// command-palette-entry =
/// ```
///
/// Available since: 1.2.0
@"command-palette-entry": RepeatableCommand = .{},

/// Show the hint line under the command palette's search field, which says
/// what to type, how many results match and what Enter does with the
/// selected one.
///
/// With `false` the line is hidden and the palette is one row shorter, so
/// the terminal under it keeps that row. A message shown while the palette
/// is open (a help answer, an action that could not run, a notification
/// that falls back to a message) brings that row back until you type again
/// or close the palette.
@"command-palette-hint": bool = true,

/// Sets the reporting format for OSC sequences that request color information.
/// The terminal core supports OSC 10 (foreground), OSC 11 (background), and
/// OSC 4 (256 color palette) queries. On Windows, ConPTY may intercept OSC 10
/// and OSC 11 queries before noctty receives them, so applications may receive
/// no reply for those queries. By default, reported values are scaled-up RGB
/// values, where each component is 16 bits. This is how most terminals report
/// these values. However, some legacy applications may require 8-bit, unscaled,
/// components. We also support turning off reporting altogether. The components
/// are lowercase hex values.
///
/// Allowable values are:
///
///   * `none` - OSC 4/10/11 queries receive no reply
///
///   * `8-bit` - Color components are return unscaled, e.g. `rr/gg/bb`
///
///   * `16-bit` - Color components are returned scaled, e.g. `rrrr/gggg/bbbb`
///
/// The default value is `16-bit`.
@"osc-color-report-format": OSCColorReportFormat = .@"16-bit",

/// If true, allows the "KAM" mode (ANSI mode 2) to be used within
/// the terminal. KAM disables keyboard input at the request of the
/// application. This is not a common feature and is not recommended
/// to be enabled. This will not be documented further because
/// if you know you need KAM, you know. If you don't know if you
/// need KAM, you don't need it.
@"vt-kam-allowed": bool = false,

/// If true, allows the running program to resize the window using the
/// xterm `CSI 8 ; rows ; columns t` escape sequence. If a parameter is zero
/// or omitted, the current size of that dimension is kept. Sizes smaller
/// than 40 columns by 10 rows are raised to that size so that a program
/// can't shrink the window to hide its output.
///
/// The request is ignored if the terminal is in a split, in a window with
/// multiple tabs, or the quick terminal, or if the window manager controls
/// the window size, such as when it is fullscreen, maximized, or tiled.
/// Sizes larger than the screen are clamped to the screen.
///
/// This is disabled by default because it lets any program, including one
/// running on a remote machine, change the size of your window.
///
/// This has no effect on Windows: the Windows-only fork has no window
/// resize action, so the request is always ignored.
///
/// Available since: 1.4.0
@"vt-window-resize-allowed": bool = false,

/// Enables or disables checksum reporting (DECRQCRA, `CSI Pi ; Pg ; Pt ;
/// Pl ; Pb ; Pr * y`). This escape sequence allows the running program to
/// ask for a checksum of an area of the screen. Terminal test suites use it
/// to check what is on the screen.
///
/// This is disabled by default because a program can ask for the checksum of
/// one cell at a time and so read back everything on the screen, including
/// the output of other programs.
///
/// While this is disabled, XTCHECKSUM (`CSI Ps # y`), which changes how the
/// checksum is calculated, is ignored as well.
///
/// Available since: 1.4.0
@"vt-xt-checksum-report": bool = false,

/// How the checksum reported for DECRQCRA (see `vt-xt-checksum-report`) is
/// calculated. This is the calculation used after a reset, like xterm's
/// `checksumExtension` resource. A running program can change it with
/// XTCHECKSUM (`CSI Ps # y`) until the next reset. The default is the
/// calculation of a real DEC terminal.
///
/// Valid values are:
///
///   * `negate` - Report the negated sum, as DEC terminals do.
///
///   * `attributes` - Add bold, underline, blink, inverse, invisible, and
///     protected attributes to the value of each cell.
///
///   * `trim` - Omit plain spaces other than the first cell of the area.
///
///   * `undrawn` - Count cells that were never written to as spaces
///     instead of skipping them.
///
///   * `full` - Use the full codepoint of each cell instead of the DEC
///     8-bit value.
///
/// Prefix a value with `no-` to disable it. For example, esctest expects
/// `no-negate,no-attributes,no-trim,full` when run with `--xterm-checksum`,
/// which is xterm's `checksumExtension: 23`.
///
/// The bits of xterm's resource are described in its
/// [man page](https://github.com/ThomasDickey/xterm-snapshots/blob/xterm-411/xterm.man#L2870-L2896)
/// and its [control sequence documentation](https://github.com/ThomasDickey/xterm-snapshots/blob/xterm-411/ctlseqs.ms#L2562-L2569),
/// but where those disagree with xterm's
/// [implementation](https://github.com/ThomasDickey/xterm-snapshots/blob/xterm-411/screen.c#L3162-L3290),
/// Ghostty follows the implementation. The documentation describes bit 3
/// as omitting cells that were never written to, but xterm skips those
/// cells by default and counts them as spaces with the bit set, which is
/// `undrawn` here. It also lists a bit 5 that xterm doesn't implement.
///
/// Available since: 1.4.0
@"vt-xt-checksum-extension": XtChecksumExtension = .{},

/// Custom shaders to run after the default shaders. This is a file path
/// to a GLSL-syntax shader for all platforms.
///
/// Official noctty packages include custom shader support. Source builds
/// disable shader compilation by default to keep ordinary developer builds
/// lighter; pass `-Dcustom-shaders=true` to enable it.
///
/// Warning: Invalid shaders can cause Ghostty to become unusable such as by
/// causing the window to be completely black. If this happens, you can
/// unset this configuration to disable the shader.
///
/// Custom shader support is based on and compatible with the Shadertoy shaders.
/// Shaders should specify a `mainImage` function and the available uniforms
/// largely match Shadertoy, with some caveats and Ghostty-specific extensions.
///
/// The uniform values available to shaders are as follows:
///
///  * `sampler2D iChannel0` - Input texture.
///
///    A texture containing the current terminal screen. If multiple custom
///    shaders are specified, the output of previous shaders is written to
///    this texture, to allow combining multiple effects.
///
///  * `vec3 iResolution` - Output texture size, `[width, height, 1]` (in px).
///
///  * `float iTime` - Time in seconds since first frame was rendered.
///
///  * `float iTimeDelta` - Time in seconds since previous frame was rendered.
///
///  * `float iFrameRate` - Average framerate. (NOT CURRENTLY SUPPORTED)
///
///  * `int iFrame` - Number of frames that have been rendered so far.
///
///  * `float iChannelTime[4]` - Current time for video or sound input. (N/A)
///
///  * `vec3 iChannelResolution[4]` - Resolutions of the 4 input samplers.
///
///    Currently only `iChannel0` exists, and `iChannelResolution[0]` is
///    identical to `iResolution`.
///
///  * `vec4 iMouse` - Mouse input info. (NOT CURRENTLY SUPPORTED)
///
///  * `vec4 iDate` - Date/time info. (NOT CURRENTLY SUPPORTED)
///
///  * `float iSampleRate` - Sample rate for audio. (N/A)
///
/// Ghostty-specific extensions:
///
///  * `vec4 iCurrentCursor` - Info about the terminal cursor.
///
///    - `iCurrentCursor.xy` is the -X, +Y corner of the current cursor.
///    - `iCurrentCursor.zw` is the width and height of the current cursor.
///
///  * `vec4 iPreviousCursor` - Info about the previous terminal cursor.
///
///  * `vec4 iCurrentCursorColor` - Color of the terminal cursor.
///
///  * `vec4 iPreviousCursorColor` - Color of the previous terminal cursor.
///
///  * `vec4 iCurrentCursorStyle` - Style of the terminal cursor
///
///    Macros simplified use are defined for the various cursor styles:
///
///    - `CURSORSTYLE_BLOCK` or `0`
///    - `CURSORSTYLE_BLOCK_HOLLOW` or `1`
///    - `CURSORSTYLE_BAR` or `2`
///    - `CURSORSTYLE_UNDERLINE` or `3`
///    - `CURSORSTYLE_LOCK` or `4`
///
///  * `vec4 iPreviousCursorStyle` - Style of the previous terminal cursor
///
///  * `vec4 iCursorVisible` - Visibility of the terminal cursor.
///
///  * `float iTimeCursorChange` - Timestamp of terminal cursor change.
///
///    When the terminal cursor changes position or color, this is set to
///    the same time as the `iTime` uniform, allowing you to compute the
///    time since the change by subtracting this from `iTime`.
///
///  * `float iTimeFocus` - Timestamp when the surface last gained iFocus.
///
///    When the surface gains focus, this is set to the current value of
///    `iTime`, similar to how `iTimeCursorChange` works. This allows you
///    to compute the time since focus was gained or lost by calculating
///    `iTime - iTimeFocus`. Use this to create animations that restart
///    when the terminal regains focus.
///
///  * `int iFocus` - Current focus state of the surface.
///
///    Set to 1.0 when the surface is focused, 0.0 when unfocused. This
///    allows shaders to detect unfocused state and avoid animation artifacts
///    from large time deltas caused by infrequent "deceptive frames"
///    (e.g., modifier key presses, link hover events in unfocused split panes).
///    Check `iFocus > 0` to determine if the surface is currently focused.
///
///  * `vec3 iPalette[256]` - The 256-color terminal palette.
///
///    RGB values for all 256 colors in the terminal palette, normalized
///    to [0.0, 1.0]. Index 0-15 are the ANSI colors, 16-231 are the 6x6x6
///    color cube, and 232-255 are the grayscale colors.
///
///  * `vec3 iBackgroundColor` - Terminal background color (RGB).
///
///  * `vec3 iForegroundColor` - Terminal foreground color (RGB).
///
///  * `vec3 iCursorColor` - Terminal cursor color (RGB).
///
///  * `vec3 iCursorText` - Terminal cursor text color (RGB).
///
///  * `vec3 iSelectionBackgroundColor` - Selection background color (RGB).
///
///  * `vec3 iSelectionForegroundColor` - Selection foreground color (RGB).
///
/// If the shader fails to compile, the shader will be ignored. Any errors
/// related to shader compilation will not show up as configuration errors
/// and only show up in the log, since shader compilation happens after
/// configuration loading on the dedicated render thread.  For interactive
/// development, use [shadertoy.com](https://shadertoy.com).
///
/// This can be repeated multiple times to load multiple shaders. The shaders
/// will be run in the order they are specified.
///
/// This can be changed at runtime and will affect all open terminals.
@"custom-shader": RepeatablePath = .{},

/// If `true` (default), the focused terminal surface will run an animation
/// loop when custom shaders are used. This uses slightly more CPU (generally
/// less than 10%) but allows the shader to animate. This only runs if there
/// are custom shaders and the terminal is focused.
///
/// This has no effect when Ghostty is built without custom shader support.
///
/// If this is set to `false`, the terminal and custom shader will only render
/// when the terminal is updated. This is more efficient but the shader will
/// not animate.
///
/// This can also be set to `always`, which will always run the animation
/// loop regardless of whether the terminal is focused or not. The animation
/// loop will still only run when custom shaders are used. Note that this
/// will use more CPU per terminal surface and can become quite expensive
/// depending on the shader and your terminal usage.
///
/// This can be changed at runtime and will affect all open terminals.
@"custom-shader-animation": CustomShaderAnimation = .true,

/// Bell features to enable if bell support is available in your runtime. Not
/// all features are available on all runtimes. The format of this is a list of
/// features to enable separated by commas. If you prefix a feature with `no-`
/// then it is disabled. If you omit a feature, its default value is used.
///
/// Valid values are:
///
///  * `system`
///
///    Instruct the system to notify the user using built-in system functions.
///    This could result in an audiovisual effect, a notification, or something
///    else entirely. Changing these effects requires altering system settings.
///
///  * `audio`
///
///    Play a custom sound.
///
///  * `attention` *(enabled by default)*
///
///    Request the user's attention when Ghostty is unfocused, until it has
///    received focus again. The exact behavior depends on the runtime and
///    operating system.
///
///  * `title` *(enabled by default)*
///
///    Prepend a bell emoji (🔔) to the title of the alerted surface until the
///    terminal is re-focused or interacted with (such as on keyboard input).
///
///  * `border`
///
///    Display a border around the alerted surface until the terminal is
///    re-focused or interacted with (such as on keyboard input).
///
/// Example: `audio`, `no-audio`, `system`, `no-system`
///
/// On Windows, `system` plays the sound set in Windows' Sound settings,
/// `attention` flashes the window's taskbar button until the window is in
/// front, `title` puts the bell on the tab and the window caption (not for the
/// terminal you are typing into) and `audio` plays `bell-audio-path` at
/// `bell-audio-volume`. `border` has no effect. The default plays no sound.
///
/// Available since: 1.2.0
@"bell-features": BellFeatures = .{},

/// If `audio` is an enabled bell feature, this is a path to an audio file. If
/// the path is not absolute, it is considered relative to the directory of the
/// configuration file that it is referenced from, or from the current working
/// directory if this is used as a CLI flag. The path may be prefixed with `~/`
/// to reference the user's home directory.
@"bell-audio-path": ?Path = null,

/// If `audio` is an enabled bell feature, this is the volume to play the audio
/// file at (relative to the system volume). This is a floating point number
/// ranging from 0.0 (silence) to 1.0 (as loud as possible). The default is 0.5.
@"bell-audio-volume": f64 = 0.5,

/// Control the in-app notifications that Ghostty shows.
///
/// Possible notifications are:
///
///   - `clipboard-copy` (default: true) - Show a notification when text is copied
///     to the clipboard.
///   - `config-reload` (default: true) - Show a notification when
///     the configuration is reloaded.
///
/// To specify a notification to enable, specify the name of the notification.
/// To specify a notification to disable, prefix the name with `no-`. For
/// example, to disable `clipboard-copy`, set this configuration to
/// `no-clipboard-copy`. To enable it, set this configuration to `clipboard-copy`.
///
/// Multiple notifications can be enabled or disabled by separating them
/// with a comma.
///
/// A value of "false" will disable all notifications. A value of "true" will
/// enable all notifications.
///
/// Controls native application notifications emitted by the Windows-only fork
/// itself, such as clipboard-copy and config-reload notifications.
@"app-notifications": AppNotifications = .{},

/// Retained compatibility settings from Linux-specific runtime features.
///
/// These keys continue to parse so existing configs remain loadable.
///
/// In the Windows-only fork they are compatibility inputs to the Win32 Job
/// Object planning layer. They are opt-in and apply only to Windows-local
/// child processes; WSL launches are not attached because a Windows Job Object
/// cannot safely enforce limits on the Linux process tree behind `wsl.exe`.
///
/// Retained compatibility setting from Linux-specific runtime features.
///
/// Selects whether the Win32 Job Object planning layer should synthesize a
/// compatibility plan. `.never` preserves default Windows behavior.
@"linux-cgroup": LinuxCgroup = .never,

/// Retained compatibility setting from Linux-specific runtime features.
///
/// Compatibility input for Win32 Job Object planning. When `linux-cgroup` is
/// enabled for a Windows-local launch, this sets `JOB_OBJECT_LIMIT_JOB_MEMORY`.
@"linux-cgroup-memory-limit": ?u64 = null,

/// Retained compatibility setting from Linux-specific runtime features.
///
/// Compatibility input for Win32 Job Object planning. When `linux-cgroup` is
/// enabled for a Windows-local launch, this sets
/// `JOB_OBJECT_LIMIT_ACTIVE_PROCESS`.
@"linux-cgroup-processes-limit": ?u64 = null,

/// Retained compatibility setting from Linux-specific runtime features.
///
/// Compatibility input for Win32 Job Object planning. When true, Job Object
/// creation, limit setup, attachment failure, or unsupported WSL targets fail
/// the launch instead of continuing without limits.
@"linux-cgroup-hard-fail": bool = false,

/// Windows-only Job Object cleanup policy.
///
/// When true with `linux-cgroup` enabled, closing the Job Object terminates all
/// attached processes. The default remains false so normal launches preserve
/// existing detached-child behavior. Interactive validation enables this with
/// hard-fail attachment to make descendant cleanup deterministic.
@"windows-job-object-kill-on-close": bool = false,

/// Controls Windows console UTF-8 setup for bare interactive Command Prompt
/// launches and interactive PowerShell sessions. This has no effect on WSL or
/// Git Bash sessions.
///
/// The available modes are:
///
///   * `auto` (default) - Enable UTF-8 unless either the machine ANSI or OEM
///     code page is a legacy CJK page: 932 (Shift-JIS), 936 (GBK), 949
///     (Unified Hangul Code), 950 (Big5), or 1361 (Johab). Those code pages
///     are left unchanged to avoid breaking programs that depend on them.
///   * `always` - Enable UTF-8 even when a legacy CJK code page is active.
///   * `never` - Do not set an environment signal, change Command Prompt
///     arguments, or alter PowerShell console encodings.
///
/// For an interactive `cmd.exe` with no command payload of its own, the
/// preamble runs `chcp 65001` silently before the prompt and is a no-op when
/// the live console is already UTF-8. Non-payload switches (`/d`, `/q`,
/// `/v:on`, ...) are preserved in order and the preamble is appended after
/// them; a `/c`, `/r`, or `/k` payload is left byte-for-byte unchanged.
///
/// The PowerShell half is performed by the injected shell-integration script,
/// not by noctty itself: it sets `[Console]::InputEncoding` and
/// `[Console]::OutputEncoding` only when their live code pages differ. It
/// therefore requires automatic shell-integration injection to have happened.
/// With `shell-integration = none`, or with a PowerShell command line that
/// injection declines (`-Command` other than a Developer PowerShell
/// profile's, `-File`, `-EncodedCommand`, `-NonInteractive`), `utf8-console`
/// has no effect on PowerShell at all. The `cmd.exe` half does not depend on
/// shell integration.
@"utf8-console": Utf8Console = .auto,

/// Retained compatibility settings from the removed GTK runtime.
///
/// These keys continue to parse so existing configs remain loadable, but they
/// have no effect in the Windows-only fork unless a field explicitly documents
/// otherwise.
///
/// Retained compatibility setting from the removed GTK runtime.
///
/// This has no effect in the Windows-only fork.
@"gtk-opengl-debug": bool = builtin.mode == .debug,

/// Deprecated compatibility alias for `single-instance`.
///
/// This is retained so older configurations continue to parse cleanly in the
/// Windows-only fork. New configurations should use `single-instance`.
@"gtk-single-instance": GtkSingleInstance = GtkSingleInstance.default,

/// Retained compatibility setting from the removed GTK runtime.
///
/// This has no effect in the Windows-only fork.
@"gtk-titlebar": bool = true,

/// Retained compatibility setting from the removed GTK runtime.
///
/// This has no effect in the Windows-only fork.
@"gtk-tabs-location": GtkTabsLocation = .top,

/// Retained compatibility setting from the removed GTK runtime.
///
/// This has no effect in the Windows-only fork.
@"gtk-tabs-inverted": bool = false,

/// Retained compatibility setting from the removed GTK runtime.
///
/// This has no effect in the Windows-only fork.
@"gtk-titlebar-hide-when-maximized": bool = false,

/// Retained compatibility setting from the removed GTK runtime.
///
/// This has no effect in the Windows-only fork.
@"gtk-toolbar-style": GtkToolbarStyle = .raised,

/// Retained compatibility setting from the removed GTK runtime.
///
/// This has no effect in the Windows-only fork.
@"gtk-titlebar-style": GtkTitlebarStyle = .native,

/// Retained compatibility setting from the removed GTK runtime.
///
/// This has no effect in the Windows-only fork.
@"gtk-wide-tabs": bool = true,

/// Retained compatibility setting from the removed GTK runtime.
///
/// This has no effect in the Windows-only fork.
@"gtk-horizontal-tab-scroll": bool = true,

/// Retained compatibility setting from the removed GTK runtime.
///
/// This has no effect in the Windows-only fork.
@"gtk-custom-css": RepeatablePath = .{},

/// If `true` (default), applications running in the terminal can show desktop
/// notifications using certain escape sequences such as OSC 9 or OSC 777.
///
/// This also covers the notification noctty shows when a program in a tab
/// you are not looking at reports through the program status protocol
/// (OSC 7501) that it is blocked on you, done, or failed.
@"desktop-notifications": bool = true,

/// If `true` (default), applications running in the terminal can show
/// graphical progress bars using the ConEmu OSC 9;4 escape sequence.
/// If `false`, progress bar sequences are silently ignored.
///
/// On Windows this also controls the taskbar progress that a program's
/// status (OSC 7501) drives. Tab status badges are not affected.
@"progress-style": bool = true,

/// Modifies the color used for bold text in the terminal.
///
/// This can be set to a specific color, using the same format as
/// `background` or `foreground` (e.g. `#RRGGBB` but other formats
/// are also supported; see the aforementioned documentation). If a
/// specific color is set, this color will always be used for the default
/// bold text color. It will set the rest of the bold colors to `bright`.
///
/// This can also be set to `bright`, which uses the bright color palette
/// for bold text. For example, if the text is red, then the bold will
/// use the bright red color. The terminal palette is set with `palette`
/// but can also be overridden by the terminal application itself using
/// escape sequences such as OSC 4. (Since Ghostty 1.2.0, the previous
/// configuration `bold-is-bright` is deprecated and replaced by this
/// usage).
///
/// Available since Ghostty 1.2.0.
@"bold-color": ?BoldColor = null,

/// The opacity level (opposite of transparency) of the faint text. A value of
/// 1 is fully opaque and a value of 0 is fully transparent. A value less than 0
/// or greater than 1 will be clamped to the nearest valid value.
///
/// When text is both faint (SGR 2) and reversed (SGR 7), noctty blends the
/// foreground toward the cell background before swapping the colors. Either
/// order gives the same subdued background and fully opaque text.
///
/// Available since Ghostty 1.2.0.
@"faint-opacity": f64 = 0.5,

/// This will be used to set the `TERM` environment variable.
/// HACK: We set this with an `xterm` prefix because vim uses that to enable key
/// protocols (specifically this will enable `modifyOtherKeys`), among other
/// features. An option exists in vim to modify this: `:set
/// keyprotocol=ghostty:kitty`, however a bug in the implementation prevents it
/// from working properly. https://github.com/vim/vim/pull/13211 fixes this.
term: []const u8 = "xterm-ghostty",

/// String to send when we receive `ENQ` (`0x05`) from the command that we are
/// running. Defaults to an empty string if not set.
@"enquiry-response": []const u8 = "",

/// Configures the low-level API to use for async IO, eventing, etc.
///
/// Most users should leave this set to `auto`. This will automatically detect
/// scenarios where APIs may not be available (for example `io_uring` on
/// certain hardened kernels) and fall back to a different API. However, if
/// you want to force a specific backend for any reason, you can set this
/// here.
///
/// Based on various benchmarks, we haven't found a statistically significant
/// difference between the backends with regards to memory, CPU, or latency.
/// The choice of backend is more about compatibility and features.
///
/// Available options:
///
///   * `auto` - Automatically choose the best backend for the platform
///     based on available options.
///   * `epoll` - Use the `epoll` API
///   * `io_uring` - Use the `io_uring` API
///
/// If the selected backend is not available on the platform, Ghostty will
/// fall back to an automatically chosen backend that is available.
///
/// Changing this value requires a full application restart to take effect.
///
/// Retained as a compatibility setting in the Windows-only fork. The Win32
/// runtime uses its built-in Windows event backend, so changing this value has
/// no effect.
///
/// Available since: 1.2.0
@"async-backend": AsyncBackend = .auto,

/// Choose how noctty checks for stable releases. Installation always
/// requires your approval and closes all running sessions.
///
/// * `check` (default) checks in the background and offers Download.
/// * `download` also downloads and verifies the update in the background.
/// * `off` stops background checks and downloads. Check for Updates in the
///   command palette still works on demand.
///
/// Setup-managed and portable-marker copies can install verified updates.
/// Other copies offer the release page. Automatic checks reuse a successful
/// result for 24 hours.
@"auto-update": ?AutoUpdate = null,

/// HTTPS URL of a stable release in GitHub Releases JSON format. A mirror
/// must host the release page, downloads and redirects on the same host
/// and port. Use a URL without credentials, a query string or a fragment.
/// Invalid overrides stop checks. Checksum, signature and publisher
/// verification always apply.
///
/// Leave blank to use NOCTTY_UPDATE_FEED_URL or, if that is also blank,
/// noctty's latest GitHub release. See Updates in docs/windows.md.
@"auto-update-feed-url": ?[:0]const u8 = null,

/// The default follows this build. The built-in updater checks the
/// `stable` channel only. Choose `tip` to manage prereleases manually.
@"auto-update-channel": ?build_config.ReleaseChannel = null,

/// This is set by the CLI parser for deinit.
_arena: ?ArenaAllocator = null,

/// What a load decided of the launch (`pane_launch.Ledger`).
_launch: pane_launch.Ledger = .{},

/// The command `-e` was given on the command line, word by word, when the
/// parse took it: `finalize` applies it and the settings `-e` implies again
/// (`pane_launch.finalizeECommand`), so `-e` wins over a file `config-file`
/// names (read after the command line) whether or not a theme replays the
/// log. Null for no `-e`, and for an `-e` refused for want of a command.
_e_command: ?[]const [:0]const u8 = null,

/// The last config file that was skipped whole because it is UTF-16 text
/// that does not decode (see `textReader`); everything it set is missing from
/// this load. Lives in the arena of this load; `clone` and `loadTheme` (which
/// rebuilds the config by replay) copy it, `changeConditionalState` does not.
_undecodable_file: ?[:0]const u8 = null,
/// The theme this config's last `finalize` skipped whole because it is UTF-16
/// text that does not decode. Set afresh by every `finalize` (a theme
/// repaired since, or another theme, leaves none), and set again by the
/// `finalize` of `changeConditionalState` for the theme that state reads.
_undecodable_theme: ?[:0]const u8 = null,

/// List of diagnostics that were generated during the loading of
/// the configuration.
_diagnostics: cli.DiagnosticList = .{},

/// The conditional truths for the configuration. This is used to
/// determine if a conditional configuration matches or not.
_conditional_state: conditional.State = .{},

/// The conditional keys that are used at any point during the configuration
/// loading. This is used to speed up the conditional evaluation process.
_conditional_set: std.EnumSet(conditional.Key) = .{},

/// The steps we can use to reload the configuration after it has been loaded
/// without reopening the files. This is used in very specific cases such
/// as loadTheme which has more details on why.
_replay_steps: std.ArrayList(Replay.Step) = .empty,

/// Deprecated internal compatibility flag from the removed Linux desktop path.
/// It has no effect in the Windows-only fork.
@"_xdg-terminal-exec": bool = false,

pub fn deinit(self: *Config) void {
    if (self._arena) |arena| arena.deinit();
    self.* = undefined;
}

/// Load the configuration according to the default rules:
///
///   1. Defaults
///   2. Standard per-user config locations for the current platform
///   3. CLI flags
///   4. Recursively defined configuration files
///
pub fn load(alloc_gpa: Allocator) !Config {
    var result = try default(alloc_gpa);
    errdefer result.deinit();

    // If we have a configuration file in our home directory, parse that first.
    try result.loadDefaultFiles(alloc_gpa);

    // Parse the config from the CLI args.
    try result.loadCliArgs(alloc_gpa);

    // Parse the config files that were added from our file and CLI args.
    try result.loadRecursiveFiles(alloc_gpa);
    try result.finalize();

    return result;
}

pub fn default(alloc_gpa: Allocator) Allocator.Error!Config {
    // Build up our basic config
    var result: Config = .{
        ._arena = .init(alloc_gpa),
    };
    errdefer result.deinit();
    const alloc = result._arena.?.allocator();

    // Add our default keybindings
    try result.keybind.init(alloc);

    // Add our default command palette entries
    try result.@"command-palette-entry".init(alloc);

    return result;
}

/// Load configuration from an iterator that yields values that look like
/// command-line arguments, i.e. `--key=value`.
pub fn loadIter(
    self: *Config,
    alloc: Allocator,
    iter: anytype,
) !void {
    try cli.args.parse(Config, alloc, self, iter);
}

/// `loadIter` over a replay, failing when the replay could not copy a
/// recorded step (`Replay.Iterator.failed`): the config being rebuilt is
/// then not whole, and its caller drops it (a failed switch keeps the
/// config it had).
fn loadReplay(self: *Config, alloc: Allocator, it: *Replay.Iterator) !void {
    try self.loadIter(alloc, it);
    if (it.failed) |err| return err;
}

/// Load configuration from the target config file at `path`.
///
/// `path` must be resolved and absolute.
pub fn loadFile(self: *Config, alloc: Allocator, path: []const u8) !void {
    assert(std.fs.path.isAbsolute(path));
    // Propagate NotAFile too. A directory at the default path must be
    // recorded by loadOptionalFile as an unread configuration source.
    var file = try file_load.open(global.io(), path);
    defer file.close(global.io());

    try self.loadFsFile(alloc, &file, path, .config);
}

/// The read buffer for a config or theme file. Lines are read through it with
/// `cli.args.LineIterator`, so the tests place lines on its boundary.
const file_read_buffer_len = 2048;

/// Load config from the given File.
fn loadFsFile(self: *Config, alloc: Allocator, file: *std.Io.File, path: []const u8, role: FileRole) !void {
    std.log.info("reading configuration file path={s}", .{path});
    var buf: [file_read_buffer_len]u8 = undefined;
    var file_reader = file.reader(global.io(), &buf);
    const reader = &file_reader.interface;
    try self.loadReaderAs(alloc, reader, path, role);
}

/// Which file a load reads, for its read-failure problem: a config file it
/// was given (`loadFile`: the default one), or an included `config-file`.
const FileRole = enum {
    config,
    include,

    fn word(self: FileRole) []const u8 {
        return switch (self) {
            .config => "config file",
            .include => "config-file",
        };
    }
};

/// Configuration files may not set the one-shot `launch-layout` option.
/// Filter it before `loadIter` so neither the parsed value nor a replay step
/// can ever be created, including for recursive files and theme files.
const ConfigFileIterator = struct {
    inner: *cli.args.LineIterator,

    pub fn next(self: *@This()) ?[]const u8 {
        while (self.inner.next()) |arg| {
            if (launchLayoutArgValue(arg)) |name| {
                log.warn(
                    "{s}: ignoring launch-layout={s}; it can only be set on the command line",
                    .{ self.inner.filepath, name },
                );
                continue;
            }
            return arg;
        }
        return null;
    }

    pub fn location(self: *const @This(), alloc: Allocator) Allocator.Error!?cli.Location {
        return self.inner.location(alloc);
    }
};

/// Load config from the given Reader.
pub fn loadReader(self: *Config, alloc: Allocator, reader: *std.Io.Reader, path: []const u8) !void {
    return self.loadReaderAs(alloc, reader, path, .include);
}

fn loadReaderAs(self: *Config, alloc: Allocator, reader: *std.Io.Reader, path: []const u8, role: FileRole) !void {
    var decoded: ?[]u8 = null;
    defer if (decoded) |text| alloc.free(text);
    var decoded_reader: std.Io.Reader = undefined;
    const source = self.textReader(alloc, reader, path, switch (role) {
        .config => .config,
        .include => .include,
    }, &decoded, &decoded_reader) catch |err| switch (err) {
        error.InvalidUtf16 => return,
        else => |e| return e,
    };

    var line_iter: cli.args.LineIterator = .{ .r = source, .filepath = path };
    var iter: ConfigFileIterator = .{ .inner = &line_iter };
    try self.loadIter(alloc, &iter);
    // A read that failed partway through reads as the end of the file, and
    // what came after is missing: a problem, as a file that will not open
    // is (`loadRecursiveFiles`).
    if (line_iter.read_failed) try self.noteReadFailure(role.word(), path, true);

    try self.expandPaths(std.fs.path.dirname(path).?);
}

test "a config file whose read fails partway through is a problem, and what was read before it applies" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    var buf: [16]u8 = undefined;
    var failing = cli.args.TestFailingReader.init("font-size = 13\nprofile-command = py: x\nfont-fam", &buf);
    try cfg.loadReader(alloc, &failing.interface, "C:\\noctty-test\\more.conf");
    try testing.expect(cfg.@"font-size" == 13);
    try testing.expect(cfg.@"profile-command".get("py") != null);
    var found: usize = 0;
    for (cfg._diagnostics.items()) |diag| {
        if (!std.mem.startsWith(u8, diag.message, "error reading ")) continue;
        // The path and the error; never the file's text.
        try testing.expectEqualStrings("error reading config-file C:\\noctty-test\\more.conf: error.ReadFailed", diag.message);
        found += 1;
    }
    try testing.expectEqual(@as(usize, 1), found);
    // A whole file records nothing of the kind.
    var whole = try Config.default(alloc);
    defer whole.deinit();
    var reader: std.Io.Reader = .fixed("font-size = 13\nprofile-command = py: x\n");
    try whole.loadReader(alloc, &reader, "C:\\noctty-test\\more.conf");
    try testing.expect(whole._diagnostics.empty());
    try testing.expect(whole.@"font-size" == 13);
}

/// A read of `what` (`config-file`, `theme`) at `path` that failed partway
/// through (`LineIterator.read_failed`): recorded as a problem, "error
/// reading <what> <path>: error.ReadFailed", which never holds the file's
/// text. `replay` keeps it in the replay log too, as the other problems of a
/// config file are kept.
fn noteReadFailure(self: *Config, what: []const u8, path: []const u8, replay: bool) !void {
    const arena_alloc = self._arena.?.allocator();
    const diag: cli.Diagnostic = .{
        .message = try std.fmt.allocPrintSentinel(arena_alloc, "error reading {s} {s}: {}", .{ what, path, error.ReadFailed }, 0),
    };
    try self._diagnostics.append(arena_alloc, diag);
    if (replay) try self._replay_steps.append(arena_alloc, .{ .diagnostic = diag });
}

/// What a file the load reads is, for the problem a file that does not decode
/// records: a config file (kept in the replay log, as its other problems are)
/// or a theme (kept out of it: every `finalize` reads the current theme
/// again, so a replayed copy would carry one theme's problem into the other
/// theme's config).
const TextFile = enum {
    /// A config file the load was given (`loadFile`: the default one).
    config,
    /// An included `config-file`.
    include,
    theme,

    fn noun(self: TextFile) []const u8 {
        return switch (self) {
            .config => "config file",
            .include => "config-file",
            .theme => "theme file",
        };
    }
};

/// The text of `reader` as `LineIterator` should read it: past a UTF-8 byte
/// order mark, and UTF-16 with a byte order mark (what Windows PowerShell 5.1
/// writes for `>` and Out-File, which read as bytes is NUL-separated noise that
/// sets nothing and says nothing) decoded to UTF-8 into `decoded` (owned by the
/// caller), read through `decoded_reader`. `error.InvalidUtf16` when it does
/// not decode: the file is skipped, and `invalidUtf16` recorded why.
fn textReader(
    self: *Config,
    alloc: Allocator,
    reader: *std.Io.Reader,
    path: []const u8,
    what: TextFile,
    decoded: *?[]u8,
    decoded_reader: *std.Io.Reader,
) !*std.Io.Reader {
    bom: {
        // If the file starts with a UTF-8 byte order mark, skip it.
        // https://en.wikipedia.org/wiki/Byte_order_mark#UTF-8
        const bom: []const u8 = &.{ 0xef, 0xbb, 0xbf };
        const str = reader.peek(bom.len) catch break :bom;
        if (std.mem.eql(u8, str, bom)) {
            log.info("skipping UTF-8 byte order mark", .{});
            reader.toss(bom.len);
        }
    }
    const order = utf16ByteOrder(reader) orelse return reader;
    reader.toss(2);
    decoded.* = try self.decodeUtf16(alloc, reader, order, path, what);
    log.warn("{s}: UTF-16 text, read as such; save it as UTF-8{s}", .{ path, if (what != .theme) " so the Settings window can edit it" else "" });
    decoded_reader.* = .fixed(decoded.*.?);
    return decoded_reader;
}

/// The byte order of the UTF-16 text `reader` starts with, if its first two
/// bytes are a byte order mark. Consumes nothing.
fn utf16ByteOrder(reader: *std.Io.Reader) ?std.builtin.Endian {
    const str = reader.peek(2) catch return null;
    if (std.mem.eql(u8, str, "\xff\xfe")) return .little;
    if (std.mem.eql(u8, str, "\xfe\xff")) return .big;
    return null;
}

/// Read the rest of `reader` as UTF-16 and return it as UTF-8. A file that is
/// not valid UTF-16 (or is absurdly large) is skipped with a diagnostic; an
/// error here would otherwise end the whole configuration load. A trailing odd
/// byte, as a truncated write leaves, is dropped.
fn decodeUtf16(
    self: *Config,
    alloc: Allocator,
    reader: *std.Io.Reader,
    order: std.builtin.Endian,
    path: []const u8,
    what: TextFile,
) ![]u8 {
    const bytes = reader.allocRemaining(alloc, .limited(16 * 1024 * 1024)) catch |err| switch (err) {
        error.StreamTooLong => return self.invalidUtf16(path, what, "is too large"),
        else => |e| return e,
    };
    defer alloc.free(bytes);
    const units = try alloc.alloc(u16, bytes.len / 2);
    defer alloc.free(units);
    for (units, 0..) |*unit, i| {
        unit.* = std.mem.nativeToLittle(u16, std.mem.readInt(u16, bytes[i * 2 ..][0..2], order));
    }
    return std.unicode.utf16LeToUtf8Alloc(alloc, units) catch |err| switch (err) {
        error.OutOfMemory => error.OutOfMemory,
        else => self.invalidUtf16(path, what, "is not valid UTF-16"),
    };
}

fn invalidUtf16(self: *Config, path: []const u8, what: TextFile, reason: []const u8) error{ OutOfMemory, InvalidUtf16 } {
    const arena_alloc = self._arena.?.allocator();
    const skipped = arena_alloc.dupeSentinel(u8, path, 0) catch return error.OutOfMemory;
    switch (what) {
        .config, .include => self._undecodable_file = skipped,
        .theme => self._undecodable_theme = skipped,
    }
    const diag: cli.Diagnostic = .{
        .message = std.fmt.allocPrintSentinel(
            arena_alloc,
            "{s} {s} {s}; not reading it. Save it as UTF-8",
            .{ what.noun(), path, reason },
            0,
        ) catch return error.OutOfMemory,
    };
    self._diagnostics.append(arena_alloc, diag) catch return error.OutOfMemory;
    if (what != .theme) self._replay_steps.append(arena_alloc, .{ .diagnostic = diag }) catch return error.OutOfMemory;
    return error.InvalidUtf16;
}

/// Remove the `--launch-layout` steps at or after `from` in the replay log,
/// returning the last value they set.
///
/// `launch-layout` is one-shot, but `loadTheme` and `changeConditionalState`
/// feed `_replay_steps` straight to `loadIter`, which bypasses every guard
/// that clears the parsed field. A step left behind therefore restores the
/// value later. Two callers need this: `loadReader`, for a value a
/// configuration file set (pass the length recorded before that file parsed),
/// and the win32 runtime once it has consumed the command-line request (pass
/// `0`, so the whole history is cleared).
pub fn dropLaunchLayoutReplaySteps(self: *Config, from: usize) ?[]const u8 {
    var found: ?[]const u8 = null;
    var i = @min(from, self._replay_steps.items.len);
    while (i < self._replay_steps.items.len) : (i += 1) {
        if (self._replay_steps.items[i] == .@"-e") break;
    }
    while (i > from) {
        i -= 1;
        const arg = self._replay_steps.items[i].argText() orelse continue;
        const value = launchLayoutArgValue(arg) orelse continue;
        // Iterating backwards, so the first match is the file's last word.
        if (found == null) found = value;
        _ = self._replay_steps.orderedRemove(i);
    }
    return found;
}

fn launchLayoutArgValue(arg: []const u8) ?[]const u8 {
    const prefix = "--launch-layout";
    if (!std.mem.startsWith(u8, arg, prefix)) return null;
    if (arg.len == prefix.len) return "";
    if (arg[prefix.len] != '=') return null;
    return arg[prefix.len + 1 ..];
}

test "launch-layout is ignored in configuration files" {
    const testing = std.testing;
    const alloc = testing.allocator;

    // A configuration file is read on every start, so a layout named there
    // would replay on each launch. The value is dropped.
    {
        var reader: std.Io.Reader = .fixed("launch-layout = Project Alpha\n");
        var cfg = try Config.default(alloc);
        defer cfg.deinit();
        try cfg.loadReader(
            alloc,
            &reader,
            "/home/ghostty/.config/ghostty/config.ghostty",
        );
        try cfg.finalize();

        try testing.expect(cfg.@"launch-layout" == null);

        // And it must not come back through replay. `finalize` -> `loadTheme`
        // and `changeConditionalState` both re-run `_replay_steps` through
        // `loadIter`, which does not pass through `loadReader`.
        for (cfg._replay_steps.items) |step| {
            const arg = step.argText() orelse continue;
            try testing.expect(!std.mem.startsWith(u8, arg, "--launch-layout"));
        }

        var replayed = try Config.default(alloc);
        defer replayed.deinit();
        var replay_it = Replay.iterator(cfg._replay_steps.items, &replayed);
        try replayed.loadIter(alloc, &replay_it);
        try testing.expect(replayed.@"launch-layout" == null);
    }

    // A command-line value survives a later file load (`loadRecursiveFiles`
    // runs after `loadCliArgs`), even when the file tries to override it.
    {
        var reader: std.Io.Reader = .fixed("launch-layout = Project Beta\n");
        var cfg = try Config.default(alloc);
        defer cfg.deinit();
        cfg.@"launch-layout" = "Project Alpha";
        try cfg.loadReader(
            alloc,
            &reader,
            "/home/ghostty/.config/ghostty/config.ghostty",
        );
        try cfg.finalize();

        try testing.expectEqualStrings("Project Alpha", cfg.@"launch-layout".?);
    }

    // Theme files use a separate reader and then replay the prior config.
    // Neither path may resurrect a file-origin launch request, while an
    // explicit CLI value must still survive the theme reload.
    {
        var td = try internal_os.TempDir.init();
        defer td.deinit();
        var write_buf: [4096]u8 = undefined;
        {
            var file = try td.dir.createFile(std.testing.io, "theme", .{});
            defer file.close(std.testing.io);
            var writer = file.writer(std.testing.io, &write_buf);
            try writer.interface.writeAll(
                "launch-layout = Theme Layout\nbackground = #123abc\n",
            );
            try writer.end();
        }
        var path_buf: [std.fs.max_path_bytes]u8 = undefined;
        const path = path_buf[0..try td.dir.realPathFile(std.testing.io, "theme", &path_buf)];

        var arena = ArenaAllocator.init(alloc);
        defer arena.deinit();
        const theme_arg = try std.fmt.allocPrint(
            arena.allocator(),
            "--theme={s}",
            .{path},
        );

        var cfg = try Config.default(alloc);
        defer cfg.deinit();
        var args_iter: TestIterator = .{ .data = &.{
            "--launch-layout=CLI Layout",
            theme_arg,
        } };
        try cfg.loadIter(alloc, &args_iter);
        try cfg.finalize();
        try testing.expectEqualStrings("CLI Layout", cfg.@"launch-layout".?);

        for (cfg._replay_steps.items) |step| {
            const arg = step.argText() orelse continue;
            try testing.expect(!std.mem.eql(u8, arg, "--launch-layout=Theme Layout"));
        }
    }
}

test "launch-layout does not survive in the replay log once consumed" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    const arena_alloc = cfg._arena.?.allocator();

    // What `loadCliArgs` leaves behind for `noctty --launch-layout=<name>`.
    try cfg._replay_steps.append(arena_alloc, .{
        .arg = .{ .value = try arena_alloc.dupeSentinel(u8, "--launch-layout=Project Alpha", 0) },
    });
    try cfg._replay_steps.append(arena_alloc, .{ .@"-e" = .none });
    try cfg._replay_steps.append(arena_alloc, .{
        .arg = .{ .value = try arena_alloc.dupeSentinel(u8, "tool.exe", 0) },
    });
    try cfg._replay_steps.append(arena_alloc, .{
        .arg = .{ .value = try arena_alloc.dupeSentinel(u8, "--launch-layout=child-option", 0) },
    });
    cfg.@"launch-layout" = "Project Alpha";

    // Startup consumes the request. Clearing the field alone is not enough:
    // `loadTheme` and `changeConditionalState` replay `_replay_steps` through
    // `loadIter`, and a per-window clone inherits that history.
    cfg.@"launch-layout" = null;
    try testing.expectEqualStrings(
        "Project Alpha",
        cfg.dropLaunchLayoutReplaySteps(0).?,
    );

    var replayed = try Config.default(alloc);
    defer replayed.deinit();
    var replay_it = Replay.iterator(cfg._replay_steps.items, &replayed);
    try replayed.loadIter(alloc, &replay_it);
    try testing.expect(replayed.@"launch-layout" == null);
    const command = replayed.@"initial-command" orelse return error.TestExpectedEqual;
    switch (command) {
        .shell => return error.TestExpectedEqual,
        .direct => |argv| {
            try testing.expectEqual(@as(usize, 2), argv.len);
            try testing.expectEqualStrings("tool.exe", argv[0]);
            try testing.expectEqualStrings("--launch-layout=child-option", argv[1]);
        },
    }
}

test "handle bom in config files" {
    const testing = std.testing;
    const alloc = testing.allocator;

    {
        const data = "\xef\xbb\xbfabnormal-command-exit-runtime = 2500\n";
        var reader: std.Io.Reader = .fixed(data);
        var cfg = try Config.default(alloc);
        defer cfg.deinit();
        try cfg.loadReader(
            alloc,
            &reader,
            "/home/ghostty/.config/ghostty/config.ghostty",
        );
        try cfg.finalize();

        try testing.expect(cfg._diagnostics.empty());
        try testing.expectEqual(
            2500,
            cfg.@"abnormal-command-exit-runtime",
        );
    }

    {
        const data = "abnormal-command-exit-runtime = 2500\n";
        var reader: std.Io.Reader = .fixed(data);
        var cfg = try Config.default(alloc);
        defer cfg.deinit();
        try cfg.loadReader(
            alloc,
            &reader,
            "/home/ghostty/.config/ghostty/config.ghostty",
        );
        try cfg.finalize();

        try testing.expect(cfg._diagnostics.empty());
        try testing.expectEqual(
            2500,
            cfg.@"abnormal-command-exit-runtime",
        );
    }
}

/// `text` as the bytes of a UTF-16 file, byte order mark first.
fn testUtf16Bytes(alloc: Allocator, text: []const u8, order: std.builtin.Endian) ![]u8 {
    const units = try std.unicode.utf8ToUtf16LeAlloc(alloc, text);
    defer alloc.free(units);
    var out: std.ArrayListUnmanaged(u8) = .empty;
    errdefer out.deinit(alloc);
    try out.appendSlice(alloc, if (order == .little) "\xff\xfe" else "\xfe\xff");
    for (units) |unit| {
        var pair: [2]u8 = undefined;
        std.mem.writeInt(u16, &pair, std.mem.littleToNative(u16, unit), order);
        try out.appendSlice(alloc, &pair);
    }
    return out.toOwnedSlice(alloc);
}

test "UTF-16 config files are read as the text they hold" {
    const testing = std.testing;
    const alloc = testing.allocator;
    // What Windows PowerShell 5.1 writes for `'...' > config`: UTF-16LE with
    // a byte order mark and CRLF. The comment holds a character outside the
    // basic plane, which takes a surrogate pair.
    const text = "font-size = 14\r\n# caf\u{e9} \u{1f680}\r\ncursor-style = bar\r\n";
    for ([_]std.builtin.Endian{ .little, .big }) |order| {
        const data = try testUtf16Bytes(alloc, text, order);
        defer alloc.free(data);
        var reader: std.Io.Reader = .fixed(data);
        var cfg = try Config.default(alloc);
        defer cfg.deinit();
        try cfg.loadReader(alloc, &reader, "/home/ghostty/.config/ghostty/config.ghostty");
        try cfg.finalize();
        try testing.expect(cfg._diagnostics.empty());
        try testing.expectEqual(@as(f32, 14), cfg.@"font-size");
        try testing.expect(cfg.@"cursor-style" == .bar);
    }

    // A truncated write leaves half a code unit: the last byte is dropped.
    {
        const whole = try testUtf16Bytes(alloc, "font-size = 15\n", .little);
        defer alloc.free(whole);
        const data = try std.mem.concat(alloc, u8, &.{ whole, "\x0a" });
        defer alloc.free(data);
        var reader: std.Io.Reader = .fixed(data);
        var cfg = try Config.default(alloc);
        defer cfg.deinit();
        try cfg.loadReader(alloc, &reader, "/home/ghostty/.config/ghostty/config.ghostty");
        try testing.expect(cfg._diagnostics.empty());
        try testing.expectEqual(@as(f32, 15), cfg.@"font-size");
    }

    // A lone surrogate is not text. The file is skipped with a diagnostic that
    // names it, and loading goes on: an error here would end the whole load,
    // since an included file is read the same way.
    {
        const data = "\xff\xfe\x00\xd8f\x00o\x00";
        var reader: std.Io.Reader = .fixed(data);
        var cfg = try Config.default(alloc);
        defer cfg.deinit();
        try cfg.loadReader(alloc, &reader, "/home/ghostty/.config/ghostty/config.ghostty");
        try testing.expectEqual(@as(usize, 1), cfg._diagnostics.list.items.len);
        try testing.expect(std.mem.indexOf(u8, cfg._diagnostics.list.items[0].message, "config.ghostty") != null);
        try testing.expect(std.mem.indexOf(u8, cfg._diagnostics.list.items[0].message, "UTF-16") != null);
        try testing.expectEqual(@as(f32, 12), cfg.@"font-size");
        // Callers that must not act on a partial load can tell which file it was.
        try testing.expectEqualStrings("/home/ghostty/.config/ghostty/config.ghostty", cfg._undecodable_file.?);
    }
}

test "the record of a skipped UTF-16 file survives the theme replay and a clone" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "bad16.conf", .data = "\xff\xfe\x00\xd8f\x00o\x00" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "x.theme", .data = "cursor-style = underline\n" });
    const bad_path = try tmp.dir.realPathFileAlloc(std.testing.io, "bad16.conf", alloc);
    defer alloc.free(bad_path);
    const theme_path = try tmp.dir.realPathFileAlloc(std.testing.io, "x.theme", alloc);
    defer alloc.free(theme_path);

    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    try cfg.loadFile(alloc, bad_path);
    const text = try std.fmt.allocPrint(alloc, "theme = {s}\n", .{theme_path});
    defer alloc.free(text);
    var reader: std.Io.Reader = .fixed(text);
    try cfg.loadReader(alloc, &reader, "/home/ghostty/.config/ghostty/config.ghostty");
    try testing.expect(cfg._undecodable_file != null);

    // finalize loads the theme by rebuilding the config from its replay steps.
    try cfg.finalize();
    try testing.expect(cfg.@"cursor-style" == .underline);
    try testing.expectEqualStrings(bad_path, cfg._undecodable_file.?);

    var copy = try cfg.clone(alloc);
    defer copy.deinit();
    try testing.expectEqualStrings(bad_path, copy._undecodable_file.?);
}

test "a UTF-16 config file on disk is read through loadFile" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const data = try testUtf16Bytes(alloc, "font-size = 16\r\n", .little);
    defer alloc.free(data);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config.ghostty", .data = data });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "config.ghostty", alloc);
    defer alloc.free(path);

    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    try cfg.loadFile(alloc, path);
    try testing.expect(cfg._diagnostics.empty());
    try testing.expectEqual(@as(f32, 16), cfg.@"font-size");
}

/// `len` bytes of comment lines, each at most 65 bytes, for placing the next
/// line at a chosen offset in a test config file. `len` must be at least 2.
fn testCommentLines(alloc: Allocator, len: usize) ![]u8 {
    assert(len >= 2);
    const out = try alloc.alloc(u8, len);
    var pos: usize = 0;
    while (pos < len) {
        const remaining = len - pos;
        // The last line takes what is left, so no 1-byte remainder is left
        // over for a line that cannot hold a '#'.
        const line_len = if (remaining >= 66) 64 else remaining;
        out[pos] = '#';
        @memset(out[pos + 1 .. pos + line_len - 1], 'x');
        out[pos + line_len - 1] = '\n';
        pos += line_len;
    }
    return out;
}

test "loadFile reads lines after an ignored line that ends at the read buffer boundary" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const boundary = file_read_buffer_len;
    const setting = "font-size = 77\n";

    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    const Case = struct {
        name: []const u8,
        /// Bytes before `setting`: comment lines, then `blank` blank lines.
        before: usize,
        blank: usize = 0,
        /// Comment bytes after `setting`, then `tail`.
        after: usize = 0,
        tail: []const u8 = "",
    };
    const cases = [_]Case{
        // A comment line ends exactly at the end of the buffer. Before the
        // fix the loader took that for the end of the file and silently
        // dropped every setting after it.
        .{ .name = "comment run", .before = boundary },
        // The same with blank lines.
        .{ .name = "blank line run", .before = boundary, .blank = 40 },
        // The setting itself crosses the boundary.
        .{ .name = "setting across the boundary", .before = boundary - 8 },
        // The file ends exactly at the boundary, on the setting...
        .{ .name = "setting ends the file at the boundary", .before = boundary - setting.len },
        // ...and on a comment after it.
        .{ .name = "comment ends the file at the boundary", .before = 100, .after = boundary - 100 - setting.len },
        // The next call after the setting refills the buffer from just past
        // the setting, so a comment run of exactly one buffer after it ends
        // on the next boundary, before a second setting.
        .{
            .name = "comment runs end at two boundaries",
            .before = boundary,
            .after = boundary,
            .tail = "cursor-style = underline\n",
        },
    };

    for (cases, 0..) |case, i| {
        errdefer std.debug.print("case failed: {s}\n", .{case.name});

        var data: std.ArrayList(u8) = .empty;
        defer data.deinit(alloc);
        const comments_before = try testCommentLines(alloc, case.before - case.blank);
        defer alloc.free(comments_before);
        try data.appendSlice(alloc, comments_before);
        try data.appendNTimes(alloc, '\n', case.blank);
        try testing.expectEqual(case.before, data.items.len);
        try data.appendSlice(alloc, setting);
        if (case.after > 0) {
            const comments_after = try testCommentLines(alloc, case.after);
            defer alloc.free(comments_after);
            try data.appendSlice(alloc, comments_after);
        }
        try data.appendSlice(alloc, case.tail);

        const name = try std.fmt.allocPrint(alloc, "case{d}.ghostty", .{i});
        defer alloc.free(name);
        try tmp.dir.writeFile(std.testing.io, .{ .sub_path = name, .data = data.items });
        const path = try tmp.dir.realPathFileAlloc(std.testing.io, name, alloc);
        defer alloc.free(path);

        var cfg = try Config.default(alloc);
        defer cfg.deinit();
        try cfg.loadFile(alloc, path);
        try testing.expect(cfg._diagnostics.empty());
        try testing.expectEqual(@as(f32, 77), cfg.@"font-size");
        if (case.tail.len > 0) try testing.expect(cfg.@"cursor-style" == .underline);
    }
}

pub const OptionalFileAction = enum { loaded, not_found, @"error" };

/// Load optional configuration file from `path`. All errors are ignored.
///
/// Returns the action that was taken.
pub fn loadOptionalFile(
    self: *Config,
    alloc: Allocator,
    path: []const u8,
) OptionalFileAction {
    if (self.loadFile(alloc, path)) {
        return .loaded;
    } else |err| switch (err) {
        error.FileNotFound => return .not_found,
        else => {
            std.log.warn(
                "error reading optional config file, not loading err={} path={s}",
                .{ err, path },
            );
            // A default file that is there and will not open is a problem,
            // as an included one is (`loadRecursiveFiles`): its path and the
            // error, never its text. Without it the load reads as if the
            // file set nothing, and a Settings save applies that. An empty
            // one sets nothing and is no problem: older builds left the
            // template at zero bytes, and an empty file beside a legacy one
            // is kept as it is.
            if (err != error.FileIsEmpty) self.noteUnopenableDefaultFile(path, err) catch |note_err| {
                std.log.warn("could not record the problem err={}", .{note_err});
            };
            return .@"error";
        },
    }
}

fn noteUnopenableDefaultFile(self: *Config, path: []const u8, err: anyerror) Allocator.Error!void {
    const arena_alloc = self._arena.?.allocator();
    const diag: cli.Diagnostic = .{
        .message = try std.fmt.allocPrintSentinel(arena_alloc, "error opening config file {s}: {}", .{ path, err }, 0),
    };
    try self._diagnostics.append(arena_alloc, diag);
    try self._replay_steps.append(arena_alloc, .{ .diagnostic = diag });
}

fn writeConfigTemplate(path: []const u8) !void {
    log.info("creating template config file: path={s}", .{path});
    // `createDirPath` refuses a link to a directory, so an existing directory
    // is opened first and created only when it is missing (as `edit.openPath`
    // does).
    if (std.fs.path.dirname(path)) |dir_path| {
        if (std.Io.Dir.cwd().openDir(global.io(), dir_path, .{ .follow_symlinks = true })) |dir| {
            dir.close(global.io());
        } else |err| switch (err) {
            error.FileNotFound => try std.Io.Dir.cwd().createDirPath(global.io(), dir_path),
            else => return err,
        }
    }
    // Recheck on the opened file so a config created since the template
    // decision is preserved. Never truncate an existing file with content.
    const file = try std.Io.Dir.createFileAbsolute(global.io(), path, .{ .read = true, .truncate = false, .lock = .exclusive, .lock_nonblocking = true });
    defer file.close(global.io());
    if ((try file.stat(global.io())).size != 0) return;
    var buf: [4096]u8 = undefined;
    var file_writer = file.writer(global.io(), &buf);
    const writer = &file_writer.interface;
    try writer.print(
        @embedFile("./config-template"),
        .{ .path = path },
    );
    try writer.flush();
}

test "a light/dark switch that cannot copy a recorded problem fails, rather than rebuild a config without it" {
    const testing = std.testing;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "light", .data = "font-size = 13\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dark", .data = "font-size = 14\n" });
    const light = try tmp.dir.realPathFileAlloc(std.testing.io, "light", testing.allocator);
    defer testing.allocator.free(light);
    const dark = try tmp.dir.realPathFileAlloc(std.testing.io, "dark", testing.allocator);
    defer testing.allocator.free(dark);
    const missing = try std.fs.path.join(testing.allocator, &.{ std.fs.path.dirname(light) orelse return error.TestExpectedDir, "missing.conf" });
    defer testing.allocator.free(missing);
    // A problem the load records and replays: an include that is not there.
    const text = try std.fmt.allocPrint(testing.allocator, "theme = light:{s},dark:{s}\nconfig-file = {s}\n", .{ light, dark, missing });
    defer testing.allocator.free(text);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config", .data = text });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "config", testing.allocator);
    defer testing.allocator.free(path);
    const problem = try std.fmt.allocPrint(testing.allocator, "error opening config-file {s}: error.FileNotFound", .{missing});
    defer testing.allocator.free(problem);
    const Has = struct {
        fn recorded(cfg: *const Config, message: []const u8) bool {
            for (cfg._diagnostics.items()) |diag| if (std.mem.eql(u8, message, diag.message)) return true;
            return false;
        }
    };
    var failing = testing.FailingAllocator.init(testing.allocator, .{});
    var cfg = try Config.default(failing.allocator());
    defer cfg.deinit();
    try cfg.loadFile(failing.allocator(), path);
    try cfg.loadRecursiveFiles(failing.allocator());
    try cfg.finalize();
    try testing.expect(Has.recorded(&cfg, problem));
    // Each allocation of the switch to dark fails in turn: the switch fails,
    // or the problem is in what it built. Never a config without it.
    var index: usize = 0;
    while (index < 10_000) : (index += 1) {
        failing.fail_index = failing.alloc_index + index;
        failing.has_induced_failure = false;
        var switched = (cfg.changeConditionalState(.{ .theme = .dark }) catch |err| {
            try testing.expectEqual(error.OutOfMemory, err);
            continue;
        }) orelse return error.TestExpectedSwitch;
        defer switched.deinit();
        try testing.expect(Has.recorded(&switched, problem));
        try testing.expectEqual(@as(f32, 14), switched.@"font-size");
        if (!failing.has_induced_failure) {
            // A later switch rebuilds from the switched config's replay
            // steps, where the problem lives on only as its `.diagnostic`
            // step: switched back to light, it is still recorded.
            failing.fail_index = std.math.maxInt(usize);
            var back = (try switched.changeConditionalState(.{ .theme = .light })) orelse return error.TestExpectedSwitch;
            defer back.deinit();
            try testing.expect(Has.recorded(&back, problem));
            try testing.expectEqual(@as(f32, 13), back.@"font-size");
            break;
        }
    } else return error.TestSwitchNeverSucceeded;
}

/// `text` as UTF-16LE with a byte order mark, as Windows PowerShell 5.1's
/// `Out-File` writes it. Owned by the testing allocator.
fn testUtf16Le(text: []const u8) ![]u8 {
    const units = try std.unicode.utf8ToUtf16LeAlloc(std.testing.allocator, text);
    defer std.testing.allocator.free(units);
    const out = try std.testing.allocator.alloc(u8, 2 + units.len * 2);
    out[0] = 0xff;
    out[1] = 0xfe;
    for (units, 0..) |unit, i| std.mem.writeInt(u16, out[2 + i * 2 ..][0..2], unit, .little);
    return out;
}

test "a UTF-16 theme is decoded as a config file is, and one that does not decode is skipped and named" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const good = try testUtf16Le("font-size = 14\n");
    defer alloc.free(good);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "light", .data = good });
    // A lone high surrogate: not UTF-16.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dark", .data = "\xff\xfe\x00\xd8a\x00" });
    const light = try tmp.dir.realPathFileAlloc(std.testing.io, "light", alloc);
    defer alloc.free(light);
    const dark = try tmp.dir.realPathFileAlloc(std.testing.io, "dark", alloc);
    defer alloc.free(dark);
    const text = try std.fmt.allocPrint(alloc, "theme = light:{s},dark:{s}\n", .{ light, dark });
    defer alloc.free(text);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config", .data = text });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "config", alloc);
    defer alloc.free(path);
    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    try cfg.loadFile(alloc, path);
    try cfg.finalize();
    // The light theme's line reads, and nothing is wrong.
    try testing.expectEqual(@as(f32, 14), cfg.@"font-size");
    try testing.expect(cfg._diagnostics.empty());
    try testing.expect(cfg._undecodable_theme == null);
    // The dark one is skipped whole, and named, never its text.
    var dark_cfg = (try cfg.changeConditionalState(.{ .theme = .dark })) orelse return error.TestExpectedSwitch;
    defer dark_cfg.deinit();
    try testing.expectEqual(@as(f32, 12), dark_cfg.@"font-size");
    try testing.expect(std.mem.eql(u8, dark, dark_cfg._undecodable_theme orelse return error.TestExpectedSkipped));
    try testing.expect(dark_cfg._undecodable_file == null);
    const expected = try std.fmt.allocPrint(alloc, "theme file {s} is not valid UTF-16; not reading it. Save it as UTF-8", .{dark});
    defer alloc.free(expected);
    var named: usize = 0;
    for (dark_cfg._diagnostics.items()) |diag| {
        if (std.mem.eql(u8, expected, diag.message)) named += 1;
    }
    try testing.expectEqual(@as(usize, 1), named);
    // And it does not ride into the light config rebuilt from the dark one.
    var back = (try dark_cfg.changeConditionalState(.{ .theme = .light })) orelse return error.TestExpectedSwitch;
    defer back.deinit();
    try testing.expectEqual(@as(f32, 14), back.@"font-size");
    try testing.expect(back._diagnostics.empty());
    try testing.expect(back._undecodable_theme == null);
}

test "a theme repaired between two finalizes leaves no stale marker, and one that stays broken is named once" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "theme", .data = "\xff\xfe\x00\xd8a\x00" });
    const theme = try tmp.dir.realPathFileAlloc(std.testing.io, "theme", alloc);
    defer alloc.free(theme);
    const text = try std.fmt.allocPrint(alloc, "theme = {s}\n", .{theme});
    defer alloc.free(text);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config", .data = text });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "config", alloc);
    defer alloc.free(path);
    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    try cfg.loadFile(alloc, path);
    // Finalized twice, as `+validate-config` does after `Config.load`: the
    // broken theme is named once.
    try cfg.finalize();
    try cfg.finalize();
    try testing.expect(std.mem.eql(u8, theme, cfg._undecodable_theme orelse return error.TestExpectedSkipped));
    const expected = try std.fmt.allocPrint(alloc, "theme file {s} is not valid UTF-16; not reading it. Save it as UTF-8", .{theme});
    defer alloc.free(expected);
    var named: usize = 0;
    for (cfg._diagnostics.items()) |diag| {
        if (std.mem.eql(u8, expected, diag.message)) named += 1;
    }
    try testing.expectEqual(@as(usize, 1), named);
    // Repaired and finalized again: read, with no marker and no problem left.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "theme", .data = "font-size = 14\n" });
    try cfg.finalize();
    try testing.expectEqual(@as(f32, 14), cfg.@"font-size");
    try testing.expect(cfg._undecodable_theme == null);
    try testing.expect(cfg._undecodable_file == null);
    for (cfg._diagnostics.items()) |diag| try testing.expect(!std.mem.eql(u8, expected, diag.message));
    // Broken again: the theme's values go with it.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "theme", .data = "\xff\xfe\x00\xd8a\x00" });
    try cfg.finalize();
    try testing.expectEqual(@as(f32, 12), cfg.@"font-size");
    try testing.expect(cfg._undecodable_theme != null);
}

test "a default config file that is there and will not open is a problem, naming the file and not its text" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config.ghostty", .data = "font-size = 13\n" });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "config.ghostty", alloc);
    defer alloc.free(path);
    // Another program holds it with no sharing.
    const win32_sys = @import("../apprt/win32/sys.zig");
    const win32_types = @import("../apprt/win32_types.zig");
    const wide = try @import("../apprt/win32_prefixed_path.zig").sliceToPrefixedFileW(path);
    const handle = win32_sys.CreateFileW(wide.span().ptr, win32_types.GENERIC_READ, 0, null, win32_types.OPEN_EXISTING, 0, null);
    if (handle == std.os.windows.INVALID_HANDLE_VALUE) return error.CouldNotHoldFile;
    var held = true;
    defer if (held) std.os.windows.CloseHandle(handle);
    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    try testing.expectEqual(OptionalFileAction.@"error", cfg.loadOptionalFile(alloc, path));
    try testing.expectEqual(@as(f32, 12), cfg.@"font-size");
    const prefix = try std.fmt.allocPrint(alloc, "error opening config file {s}: error.", .{path});
    defer alloc.free(prefix);
    var named: usize = 0;
    for (cfg._diagnostics.items()) |diag| {
        try testing.expect(std.mem.indexOf(u8, diag.message, "font-size") == null);
        if (std.mem.startsWith(u8, diag.message, prefix)) named += 1;
    }
    try testing.expectEqual(@as(usize, 1), named);
    // Once it opens, it loads, with no problem.
    std.os.windows.CloseHandle(handle);
    held = false;
    var after = try Config.default(alloc);
    defer after.deinit();
    try testing.expectEqual(OptionalFileAction.loaded, after.loadOptionalFile(alloc, path));
    try testing.expectEqual(@as(f32, 13), after.@"font-size");
    try testing.expect(after._diagnostics.empty());
    // An empty one sets nothing and is no problem either.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config.ghostty", .data = "" });
    var empty = try Config.default(alloc);
    defer empty.deinit();
    _ = empty.loadOptionalFile(alloc, path);
    try testing.expect(empty._diagnostics.empty());
}

test "a UTF-16 theme whose read fails partway is a problem of the theme, not the end of the load" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // Longer than the reader's first fill, so the mark is read and the
    // decode's read of the rest is the one that fails.
    var text: std.Io.Writer.Allocating = .init(alloc);
    defer text.deinit();
    try text.writer.writeAll("font-size = 14\n");
    for (0..400) |_| try text.writer.writeAll("# padding\n");
    const utf16 = try testUtf16Le(text.written());
    defer alloc.free(utf16);
    try testing.expect(utf16.len > 2 * file_read_buffer_len);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "theme", .data = utf16 });
    const theme = try tmp.dir.realPathFileAlloc(std.testing.io, "theme", alloc);
    defer alloc.free(theme);
    const config_text = try std.fmt.allocPrint(alloc, "theme = {s}\n", .{theme});
    defer alloc.free(config_text);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config", .data = config_text });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "config", alloc);
    defer alloc.free(path);
    // Another program locks the bytes past the first fill.
    var locker = try tmp.dir.openFile(std.testing.io, "theme", .{ .mode = .read_write });
    defer locker.close(std.testing.io);
    var io: std.os.windows.IO_STATUS_BLOCK = undefined;
    const offset: std.os.windows.LARGE_INTEGER = 2 * file_read_buffer_len;
    const length: std.os.windows.LARGE_INTEGER = @intCast(utf16.len);
    try @import("../apprt/win32/sys.zig").lockFile(locker.handle, null, null, null, &io, &offset, &length, null, 1, 1);
    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    try cfg.loadFile(alloc, path);
    try cfg.finalize();
    // The theme is skipped and named; the load goes on.
    try testing.expectEqual(@as(f32, 12), cfg.@"font-size");
    const expected = try std.fmt.allocPrint(alloc, "error reading theme {s}: error.ReadFailed", .{theme});
    defer alloc.free(expected);
    var named: usize = 0;
    for (cfg._diagnostics.items()) |diag| {
        try testing.expect(std.mem.indexOf(u8, diag.message, "font-size") == null);
        if (std.mem.eql(u8, expected, diag.message)) named += 1;
    }
    try testing.expectEqual(@as(usize, 1), named);
}

test "writeConfigTemplate writes the template with its path" {
    const alloc = std.testing.allocator;
    var tmp = std.testing.tmpDir(.{});
    defer tmp.cleanup();
    const root = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(root);
    const path = try std.fs.path.join(alloc, &.{ root, "config.ghostty" });
    defer alloc.free(path);

    try writeConfigTemplate(path);
    const content = try tmp.dir.readFileAlloc(std.testing.io, "config.ghostty", alloc, .limited(8192));
    defer alloc.free(content);
    try std.testing.expect(content.len > 0);
    try std.testing.expect(std.mem.indexOf(u8, content, path) != null);

    const user_content = "# keep this config\nfont-size = 13\n";
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config.ghostty", .data = user_content });
    try writeConfigTemplate(path);
    const preserved = try tmp.dir.readFileAlloc(std.testing.io, "config.ghostty", alloc, .limited(8192));
    defer alloc.free(preserved);
    try std.testing.expectEqualStrings(user_content, preserved);
}

test "the embedded config template has LF line endings in every checkout" {
    // The template is embedded in the executable and written as the first-run
    // config. `.gitattributes` pins it to LF; without that pin, a checkout with
    // `core.autocrlf=true` (Git for Windows' default) builds CRLF bytes into
    // the release binary, as v1.3.131's did.
    try std.testing.expect(std.mem.indexOfScalar(u8, @embedFile("./config-template"), '\r') == null);
}

fn defaultConfigIsEmpty(path: []const u8) bool {
    const io = global.io();
    const file = std.Io.Dir.openFileAbsolute(io, path, .{ .allow_directory = false }) catch return false;
    defer file.close(io);
    const stat = file.stat(io) catch return false;
    return stat.kind == .file and stat.size == 0;
}

/// Load configurations from the default configuration files. The default
/// configuration file is at `$XDG_CONFIG_HOME/noctty/config.ghostty`.
///
/// The legacy `config` file (without extension) is first loaded,
/// then `config.ghostty`.
///
/// A test build has default files only under the root its test names
/// (`file_load.test_config_root`); with none it loads nothing and writes no
/// template. Every load of a test-built App comes through here: `Config.load`
/// (`App.init`, a hard `reload_config`, a Settings save's reload) and the
/// palette's theme preview (`Host.loadPaletteThemeConfig`).
pub fn loadDefaultFiles(self: *Config, alloc: Allocator) !void {
    if (!file_load.hasConfigHome()) return;

    // Load XDG first
    const legacy_xdg_path = try file_load.legacyGhosttyDefaultXdgPath(alloc);
    defer alloc.free(legacy_xdg_path);
    const xdg_path = try file_load.defaultXdgPath(alloc);
    defer alloc.free(xdg_path);
    const xdg_loaded: bool = xdg_loaded: {
        const legacy_xdg_action = self.loadOptionalFile(alloc, legacy_xdg_path);
        const xdg_action = self.loadOptionalFile(alloc, xdg_path);
        if (xdg_action != .not_found and legacy_xdg_action != .not_found) {
            log.warn("both config files `{s}` and `{s}` exist.", .{ legacy_xdg_path, xdg_path });
            log.warn("loading them both in that order", .{});
            break :xdg_loaded true;
        }

        // Pre-rename fork installs kept their config under `winghostty/`.
        // If neither the new nor the legacy Ghostty config exists, fall
        // back to it so existing users keep their settings.
        if (xdg_action == .not_found and legacy_xdg_action == .not_found) {
            const legacy_fork_path = try file_load.legacyForkXdgPath(alloc);
            defer alloc.free(legacy_fork_path);
            if (self.loadOptionalFile(alloc, legacy_fork_path) != .not_found) {
                log.info(
                    "loaded pre-rename config path={s}; consider moving it to {s}",
                    .{ legacy_fork_path, xdg_path },
                );
                break :xdg_loaded true;
            }
        }

        // Older builds left the default template at exactly zero bytes.
        // Treat only that file as absent for the template decision; optional
        // file loading and legacy config precedence keep their semantics.
        break :xdg_loaded legacy_xdg_action != .not_found or
            (xdg_action != .not_found and !defaultConfigIsEmpty(xdg_path));
    };

    if (!xdg_loaded) {
        writeConfigTemplate(xdg_path) catch |err| {
            log.warn("error creating template config file err={}", .{err});
        };
    }
}

test "default config files: an edit to the edit-target takes effect on reload" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const alloc = testing.allocator;

    // Each case names its own scratch config home
    // (`file_load.test_config_root`), which a test build reads in place of
    // the portable root, `XDG_CONFIG_HOME` and `LOCALAPPDATA`.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const tmp_path = try tmp.dir.realPathFileAlloc(std.testing.io, ".", alloc);
    defer alloc.free(tmp_path);

    const File = struct { path: []const u8, content: []const u8 };
    const Case = struct {
        name: []const u8,
        /// The per-user config files that exist at startup.
        files: []const File,
        /// The empty folder `noctty` is a link to, if it is one.
        linked: ?[]const u8 = null,
        /// The file an edit has to land in, relative to the config home.
        target: []const u8,
    };
    const cases = [_]Case{
        .{
            .name = "ghostty/config.ghostty is never read, so it is never the target",
            .files = &.{
                .{ .path = "ghostty/config", .content = "font-size = 11\n" },
                .{ .path = "ghostty/config.ghostty", .content = "font-size = 17\n" },
            },
            .target = "ghostty/config",
        },
        .{
            .name = "ghostty/config.ghostty alone leaves the loader's new noctty file as the target",
            .files = &.{.{ .path = "ghostty/config.ghostty", .content = "font-size = 17\n" }},
            .target = "noctty/config.ghostty",
        },
        .{
            .name = "winghostty is only a fallback, so ghostty/config wins",
            .files = &.{
                .{ .path = "ghostty/config", .content = "font-size = 11\n" },
                .{ .path = "winghostty/config.ghostty", .content = "font-size = 15\n" },
            },
            .target = "ghostty/config",
        },
        .{
            .name = "winghostty alone is read, so it is the target",
            .files = &.{.{ .path = "winghostty/config.ghostty", .content = "font-size = 15\n" }},
            .target = "winghostty/config.ghostty",
        },
        .{
            .name = "winghostty beside the unread ghostty/config.ghostty",
            .files = &.{
                .{ .path = "winghostty/config.ghostty", .content = "font-size = 15\n" },
                .{ .path = "ghostty/config.ghostty", .content = "font-size = 17\n" },
            },
            .target = "winghostty/config.ghostty",
        },
        .{
            .name = "noctty overrides ghostty/config",
            .files = &.{
                .{ .path = "ghostty/config", .content = "font-size = 11\n" },
                .{ .path = "noctty/config.ghostty", .content = "font-size = 13\n" },
            },
            .target = "noctty/config.ghostty",
        },
        .{
            .name = "noctty beside the unread ghostty/config.ghostty",
            .files = &.{
                .{ .path = "noctty/config.ghostty", .content = "font-size = 13\n" },
                .{ .path = "ghostty/config.ghostty", .content = "font-size = 17\n" },
            },
            .target = "noctty/config.ghostty",
        },
        .{
            .name = "an empty noctty file does not hide a non-empty ghostty/config",
            .files = &.{
                .{ .path = "noctty/config.ghostty", .content = "" },
                .{ .path = "ghostty/config", .content = "font-size = 11\n" },
            },
            .target = "ghostty/config",
        },
        .{
            .name = "no config at all",
            .files = &.{},
            .target = "noctty/config.ghostty",
        },
        .{
            .name = "no config at all in a noctty folder that is a link",
            .files = &.{},
            .linked = "moved",
            .target = "noctty/config.ghostty",
        },
        .{
            .name = "a zero-byte default config gets the template",
            .files = &.{.{ .path = "noctty/config.ghostty", .content = "" }},
            .target = "noctty/config.ghostty",
        },
        .{
            .name = "a comment-only default config is preserved",
            .files = &.{.{ .path = "noctty/config.ghostty", .content = "# user's config\n" }},
            .target = "noctty/config.ghostty",
        },
    };

    for (cases, 0..) |case, i| {
        errdefer std.debug.print("case failed: {s}\n", .{case.name});

        const home_name = try std.fmt.allocPrint(alloc, "case{d}", .{i});
        defer alloc.free(home_name);
        try tmp.dir.createDirPath(std.testing.io, home_name);
        const home = try std.fs.path.join(alloc, &.{ tmp_path, home_name });
        defer alloc.free(home);
        file_load.test_config_root = home;
        defer file_load.test_config_root = null;

        var home_dir = try tmp.dir.openDir(std.testing.io, home_name, .{});
        defer home_dir.close(std.testing.io);
        for (case.files) |file| {
            if (std.fs.path.dirname(file.path)) |parent| try home_dir.createDirPath(std.testing.io, parent);
            try home_dir.writeFile(std.testing.io, .{ .sub_path = file.path, .data = file.content });
        }
        if (case.linked) |folder| {
            // A junction, which needs no privilege.
            try home_dir.createDirPath(std.testing.io, folder);
            try home_dir.createDirPath(std.testing.io, "noctty");
            const link = try std.fs.path.join(alloc, &.{ home, "noctty" });
            defer alloc.free(link);
            const nt_target = try std.fmt.allocPrint(alloc, "\\??\\{s}\\{s}", .{ home, folder });
            defer alloc.free(nt_target);
            try internal_os.local_path.test_links.junction(alloc, link, nt_target);
        }
        // The link goes first, as a link, so the cleanup does not follow it.
        defer if (case.linked != null) home_dir.deleteDir(std.testing.io, "noctty") catch {};

        // What a launch does first, including writing the template when
        // nothing exists.
        {
            var cfg = try Config.default(alloc);
            defer cfg.deinit();
            try cfg.loadDefaultFiles(alloc);
        }

        // Migration may fill an empty default file, but never replace content
        // or a legacy file, including when a legacy config is the edit target.
        for (case.files) |file| {
            const content = try home_dir.readFileAlloc(std.testing.io, file.path, alloc, .limited(8192));
            defer alloc.free(content);
            if (file.content.len == 0 and std.mem.eql(u8, case.target, file.path)) {
                try testing.expect(content.len > 0);
                try testing.expect(std.mem.indexOf(u8, content, "# This is the configuration file for noctty.") != null);
            } else {
                try testing.expectEqualStrings(file.content, content);
            }
        }

        // `xdg.config` joins the `noctty/config.ghostty` subdir verbatim, so
        // compare with one separator.
        const target_raw = try file_load.preferredDefaultFilePath(alloc);
        defer alloc.free(target_raw);
        const target = try alloc.dupe(u8, target_raw);
        defer alloc.free(target);
        const want = try std.fs.path.join(alloc, &.{ home, case.target });
        defer alloc.free(want);
        std.mem.replaceScalar(u8, target, '/', '\\');
        std.mem.replaceScalar(u8, want, '/', '\\');
        try testing.expectEqualStrings(want, target);

        // What Settings does: put a value into the target...
        {
            const f = try std.Io.Dir.openFileAbsolute(std.testing.io, target, .{ .mode = .read_write });
            defer f.close(std.testing.io);
            try f.writePositionalAll(std.testing.io, "font-size = 77\n", try f.length(std.testing.io));
        }

        // ...and the next launch has to see it.
        var cfg = try Config.default(alloc);
        defer cfg.deinit();
        try cfg.loadDefaultFiles(alloc);
        try testing.expectEqual(@as(f32, 77), cfg.@"font-size");
    }
}

test "default config files: a test build has none until its test names a config home" {
    const testing = std.testing;
    const alloc = testing.allocator;

    // No path to read or write (a Settings save's target, `edit.openPath`,
    // fails before it makes a folder), whatever the environment says.
    try testing.expect(!file_load.hasConfigHome());
    try testing.expectError(error.NoTestConfigRoot, file_load.defaultXdgPath(alloc));
    try testing.expectError(error.NoTestConfigRoot, file_load.legacyGhosttyDefaultXdgPath(alloc));
    try testing.expectError(error.NoTestConfigRoot, file_load.legacyForkXdgPath(alloc));
    try testing.expectError(error.NoTestConfigRoot, file_load.preferredDefaultFilePath(alloc));

    // Named, the paths are under it.
    const root = if (builtin.os.tag == .windows) "C:\\noctty-test-config-home" else "/noctty-test-config-home";
    file_load.test_config_root = root;
    defer file_load.test_config_root = null;
    try testing.expect(file_load.hasConfigHome());
    const path = try file_load.defaultXdgPath(alloc);
    defer alloc.free(path);
    try testing.expect(std.mem.startsWith(u8, path, root));
    try testing.expect(std.mem.endsWith(u8, path, "config.ghostty"));
}

/// Load and parse the CLI args.
pub fn loadCliArgs(self: *Config, alloc_gpa: Allocator) !void {
    switch (builtin.target.os.tag) {
        .windows => {},

        // Fast-path if we are Linux/BSD and have no args.
        .linux, .freebsd => if (global.args().vector.len <= 1) return,

        // Everything else we have to at least try because it may
        // not use std.os.argv.
        else => {},
    }

    // On Linux, we have a special case where if the executing
    // program is "xdg-terminal-exec" then we treat all CLI
    // args as if they are a command to execute.
    //
    // In this mode, we also behave slightly differently:
    //
    //   - The initial window title is set to the full command. This
    //     can be used with window managers to modify positioning,
    //     styling, etc. based on the command.
    //
    // See: https://github.com/Vladimir-csp/xdg-terminal-exec
    if ((comptime builtin.target.os.tag == .linux) or (comptime builtin.target.os.tag == .freebsd)) {
        if (internal_os.xdg.parseTerminalExec(global.args().vector)) |args| {
            const arena_alloc = self._arena.?.allocator();

            // First, we add an artificial "-e" so that if we
            // replay the inputs to rebuild the config (i.e. if
            // a theme is set) then we will get the same behavior.
            try self._replay_steps.append(arena_alloc, .{ .@"-e" = .none });

            // Next, take all remaining args and use that to build up
            // a command to execute.
            var builder: std.ArrayList([:0]const u8) = .empty;
            errdefer builder.deinit(arena_alloc);
            for (args) |arg_raw| {
                const arg = std.mem.sliceTo(arg_raw, 0);
                const copy = try arena_alloc.dupeSentinel(u8, arg, 0);
                try self._replay_steps.append(arena_alloc, .{ .arg = .{ .value = copy } });
                try builder.append(arena_alloc, copy);
            }

            self.@"_xdg-terminal-exec" = true;
            self.@"initial-command" = .{ .direct = try builder.toOwnedSlice(arena_alloc) };
            return;
        }
    }

    // We set config-default-files to true here because this
    // should always be reset so we can detect if it is set
    // in the CLI since it is documented as having no affect
    // from files.
    self.@"config-default-files" = true;

    // Keep track of the replay steps up to this point so we
    // can replay if we are discarding the default files.
    const replay_len_start = self._replay_steps.items.len;

    // font-family settings set via the CLI overwrite any prior values
    // rather than append. This avoids a UX oddity where you have to
    // specify `font-family=""` to clear the font families.
    const fields = &[_][]const u8{
        "font-family",
        "font-family-bold",
        "font-family-italic",
        "font-family-bold-italic",
    };
    inline for (fields) |field| @field(self, field).overwrite_next = true;
    defer {
        inline for (fields) |field| @field(self, field).overwrite_next = false;
    }

    // Initialize our CLI iterator.
    var iter = try cli.args.argsIterator(alloc_gpa, global.args());
    defer iter.deinit();
    try self.loadIter(alloc_gpa, &iter);

    // If we are not loading the default files, then we need to
    // replay the steps up to this point so that we can rebuild
    // the config without it.
    if (!self.@"config-default-files") reload: {
        const replay_len_end = self._replay_steps.items.len;
        if (replay_len_end == replay_len_start) break :reload;
        log.info("config-default-files unset, discarding configuration from default files", .{});

        var new_config = try self.cloneEmpty(alloc_gpa);
        errdefer new_config.deinit();
        var it = Replay.iterator(
            self._replay_steps.items[replay_len_start..replay_len_end],
            &new_config,
        );
        try new_config.loadReplay(alloc_gpa, &it);
        self.deinit();
        self.* = new_config;
    }

    // Any paths referenced from the CLI are relative to the current working
    // directory.
    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    try self.expandPaths(buf[0..try std.Io.Dir.cwd().realPathFile(
        global.io(),
        ".",
        &buf,
    )]);
}

/// Load and parse the config files that were added in the "config-file" key.
pub fn loadRecursiveFiles(self: *Config, alloc_gpa: Allocator) !void {
    if (self.@"config-file".value.items.len == 0) return;
    const arena_alloc = self._arena.?.allocator();

    // Keeps track of loaded files to prevent cycles.
    var loaded = std.StringHashMap(void).init(alloc_gpa);
    defer loaded.deinit();

    // We need to insert all of our loaded config-file values
    // PRIOR to the "-e" in our replay steps, since everything
    // after "-e" becomes an "initial-command". To do this, we
    // dupe the values if we find it.
    var replay_suffix: std.ArrayList(Replay.Step) = .empty;
    defer replay_suffix.deinit(alloc_gpa);
    for (self._replay_steps.items, 0..) |step, i| if (step == .@"-e") {
        // We don't need to clone the steps because they should
        // all be allocated in our arena and we're keeping our
        // arena.
        try replay_suffix.appendSlice(alloc_gpa, self._replay_steps.items[i..]);

        // Remove our old values. Again, don't need to free any
        // memory here because its all part of our arena.
        self._replay_steps.shrinkRetainingCapacity(i);
        break;
    };

    // We must use a while below and not a for(items) because we
    // may add items to the list while iterating for recursive
    // config-file entries.
    var i: usize = 0;
    while (i < self.@"config-file".value.items.len) : (i += 1) {
        const path, const optional = switch (self.@"config-file".value.items[i]) {
            .optional => |path| .{ path, true },
            .required => |path| .{ path, false },
        };

        // Error paths
        if (path.len == 0) continue;

        // All paths should already be absolute at this point because
        // they're fixed up after each load.
        assert(std.fs.path.isAbsolute(path));

        // We must only load a unique file once
        if (try loaded.fetchPut(path, {}) != null) {
            const diag: cli.Diagnostic = .{
                .message = try arena_alloc.printSentinel(
                    "config-file {s}: cycle detected",
                    .{path},
                    0,
                ),
            };

            try self._diagnostics.append(arena_alloc, diag);
            try self._replay_steps.append(arena_alloc, .{ .diagnostic = diag });
            continue;
        }

        var file = std.Io.Dir.openFileAbsolute(global.io(), path, .{}) catch |err| {
            if (err != error.FileNotFound or !optional) {
                const diag: cli.Diagnostic = .{
                    .message = try arena_alloc.printSentinel(
                        "error opening config-file {s}: {}",
                        .{ path, err },
                        0,
                    ),
                };

                try self._diagnostics.append(arena_alloc, diag);
                try self._replay_steps.append(arena_alloc, .{ .diagnostic = diag });
            }
            continue;
        };
        defer file.close(global.io());

        const stat = try file.stat(global.io());
        switch (stat.kind) {
            .file => {},
            else => |kind| {
                const diag: cli.Diagnostic = .{
                    .message = try arena_alloc.printSentinel(
                        "config-file {s}: not reading because file type is {s}",
                        .{ path, @tagName(kind) },
                        0,
                    ),
                };

                try self._diagnostics.append(arena_alloc, diag);
                try self._replay_steps.append(arena_alloc, .{ .diagnostic = diag });
                continue;
            },
        }

        try self.loadFsFile(arena_alloc, &file, path, .include);
    }

    // If we have a suffix, add that back.
    if (replay_suffix.items.len > 0) {
        try self._replay_steps.appendSlice(
            arena_alloc,
            replay_suffix.items,
        );
    }
}

/// Get the arena allocator associated with the configuration.
pub fn arenaAlloc(self: *Config) Allocator {
    return self._arena.?.allocator();
}

/// Change the state of conditionals and reload the configuration
/// based on the new state. This returns a new configuration based
/// on the new state. The caller must free the old configuration if they
/// wish.
///
/// This returns null if the conditional state would result in no changes
/// to the configuration. In this case, the caller can continue to use
/// the existing configuration or clone if they want a copy.
///
/// This doesn't re-read any files, it just re-applies the same
/// configuration with the new conditional state. Importantly, this means
/// that if you change the conditional state and the user in the interim
/// deleted a file that was referenced in the configuration, then the
/// configuration can still be reloaded.
pub fn changeConditionalState(
    self: *const Config,
    new: conditional.State,
) !?Config {
    // If the conditional state between the old and new is the same,
    // then we don't need to do anything.
    relevant: {
        inline for (@typeInfo(conditional.Key).@"enum".field_names) |field| {
            const key: conditional.Key = @field(conditional.Key, field);

            // Conditional set contains the keys that this config uses. So we
            // only continue if we use this key.
            if (self._conditional_set.contains(key) and !deepEqual(
                @TypeOf(@field(self._conditional_state, field)),
                @field(self._conditional_state, field),
                @field(new, field),
            )) {
                break :relevant;
            }
        }

        // If we got here, then we didn't find any differences between
        // the old and new conditional state that would affect the
        // configuration.
        return null;
    }

    // Create our new configuration
    const alloc_gpa = self._arena.?.child_allocator;
    var new_config = try self.cloneEmpty(alloc_gpa);
    errdefer new_config.deinit();

    // Set our conditional state so the replay below can use it
    new_config._conditional_state = new;

    // Replay all of our steps to rebuild the configuration
    var it = Replay.iterator(self._replay_steps.items, &new_config);
    try new_config.loadReplay(alloc_gpa, &it);
    try new_config.finalize();

    return new_config;
}

/// Expand the relative paths in config-files to be absolute paths
/// relative to the base directory.
fn expandPaths(self: *Config, base: []const u8) !void {
    const arena_alloc = self._arena.?.allocator();

    // Keep track of this step for replays
    try self._replay_steps.append(
        arena_alloc,
        .{ .expand = try arena_alloc.dupe(u8, base) },
    );

    // Expand all of our paths
    inline for (@typeInfo(Config).@"struct".field_names, @typeInfo(Config).@"struct".field_types) |field, field_type| {
        switch (field_type) {
            RepeatablePath, Path => {
                try @field(self, field).expand(
                    arena_alloc,
                    base,
                    &self._diagnostics,
                );
            },
            ?RepeatablePath, ?Path => {
                if (@field(self, field)) |*path| {
                    try path.expand(
                        arena_alloc,
                        base,
                        &self._diagnostics,
                    );
                }
            },
            else => {},
        }
    }
}

/// Expand tilde paths to absolute paths to the user's home directory.
/// If expansion fails, an error is logged and the original path is returned.
fn expandHome(path: []const u8, buf: []u8) []const u8 {
    if (!std.mem.startsWith(u8, path, "~/"))
        return path;

    var environ_map = global.environMap() catch |err| {
        log.warn("failed to get environment map for path={f}: {}", .{ internal_os.redact.bytes(path), err });
        return path;
    };
    defer environ_map.deinit();

    return internal_os.expandHome(global.io(), &environ_map, path, buf) catch |err| {
        log.warn("failed to expand home directory in path={f}: {}", .{ internal_os.redact.bytes(path), err });
        return path;
    };
}

fn loadTheme(self: *Config, theme: Theme) !void {
    // Load the correct theme depending on the conditional state.
    // Dark/light themes were programmed prior to conditional configuration
    // so when we introduce that we probably want to replace this.
    const name: []const u8 = switch (self._conditional_state.theme) {
        .light => theme.light,
        .dark => theme.dark,
    };

    // Find our theme file and open it. See the open function for details.
    const themefile = (try themepkg.open(
        self._arena.?.allocator(),
        name,
        &self._diagnostics,
    )) orelse return;
    const path = themefile.path;
    const file = themefile.file;
    defer file.close(global.io());
    const alloc_gpa = self._arena.?.child_allocator;

    // From this point onwards, we load the theme and do a bit of a dance
    // to achieve two separate goals:
    //
    //   (1) We want the theme to be loaded and our existing config to
    //       override the theme. So we need to load the theme and apply
    //       our config on top of it.
    //
    //   (2) We want to free existing memory that we aren't using anymore
    //       as a result of reloading the configuration.
    //
    // Point 2 is strictly a result of aur approach to point 1, but it is
    // a nice property to have to limit memory bloat as much as possible.

    // Load into a new configuration so that we can free the existing memory.
    var new_config = try self.cloneEmpty(alloc_gpa);
    errdefer new_config.deinit();

    // Decoded as a config file is (`textReader`). A theme that does not
    // decode is skipped, as one that is not there is: the config is rebuilt
    // without it, and the problem is the new config's alone, so neither an
    // earlier theme's values nor an earlier problem stays behind. UTF-16 is
    // read whole before it is decoded, so a read that fails partway skips
    // the theme too: a problem, as one that fails in a UTF-8 theme is, not
    // the end of the whole load.
    var buf: [file_read_buffer_len]u8 = undefined;
    var file_reader = file.reader(global.io(), &buf);
    var decoded: ?[]u8 = null;
    defer if (decoded) |text| alloc_gpa.free(text);
    var decoded_reader: std.Io.Reader = undefined;
    const theme_reader: ?*std.Io.Reader = new_config.textReader(alloc_gpa, &file_reader.interface, path, .theme, &decoded, &decoded_reader) catch |err| switch (err) {
        error.InvalidUtf16 => null,
        error.ReadFailed => skipped: {
            try new_config.noteReadFailure("theme", path, false);
            break :skipped null;
        },
        else => |e| return e,
    };

    // Load our theme
    if (theme_reader) |reader| {
        var line_iter: cli.args.LineIterator = .{ .r = reader, .filepath = path };
        var iter: ConfigFileIterator = .{ .inner = &line_iter };
        try new_config.loadIter(alloc_gpa, &iter);
        // As for a config file (`loadReader`); kept out of the replay log, as
        // the theme's other problems are (below).
        if (line_iter.read_failed) try new_config.noteReadFailure("theme", path, false);
    }

    // The theme file's own problems (an over-long line) stay in
    // `_diagnostics` but not in the replay log: every `finalize` reads the
    // current theme again, so a replayed copy would only carry one theme's
    // problem into the other theme's config.
    var kept: usize = 0;
    for (new_config._replay_steps.items) |step| {
        if (step == .diagnostic) continue;
        new_config._replay_steps.items[kept] = step;
        kept += 1;
    }
    new_config._replay_steps.shrinkRetainingCapacity(kept);

    // Setup our replay to be conditional.
    conditional: for (new_config._replay_steps.items) |*item| {
        switch (item.*) {
            .expand, .diagnostic => {},

            // If we see "-e" then we do NOT make the following arguments
            // conditional since they are supposed to be part of the
            // initial command.
            .@"-e" => break :conditional,

            // Change our arg to be conditional on our theme.
            .arg => |v| {
                const alloc_arena = new_config._arena.?.allocator();
                const conds = try alloc_arena.alloc(Conditional, 1);
                conds[0] = .{
                    .key = .theme,
                    .op = .eq,
                    .value = @tagName(self._conditional_state.theme),
                };
                item.* = .{ .conditional_arg = .{
                    .conditions = conds,
                    .arg = v.value,
                    .location = v.location,
                } };
            },

            .conditional_arg => |v| {
                const alloc_arena = new_config._arena.?.allocator();
                const conds = try alloc_arena.alloc(Conditional, v.conditions.len + 1);
                conds[0] = .{
                    .key = .theme,
                    .op = .eq,
                    .value = @tagName(self._conditional_state.theme),
                };
                @memcpy(conds[1..], v.conditions);
                item.* = .{ .conditional_arg = .{
                    .conditions = conds,
                    .arg = v.arg,
                    .location = v.location,
                } };
            },
        }
    }

    // Replay our previous inputs so that we can override values
    // from the theme. The theme lines an earlier `loadTheme` left in the
    // log (a config finalized again) are not: the theme was just read.
    var slice_it = Replay.iterator(self._replay_steps.items, &new_config);
    slice_it.skip_theme_lines = true;
    try new_config.loadReplay(alloc_gpa, &slice_it);

    // The replay re-applies values, not the loader's record of a file it
    // skipped; carry that over before the old arena goes.
    if (self._undecodable_file) |skipped| {
        new_config._undecodable_file = try new_config._arena.?.allocator().dupeSentinel(u8, skipped, 0);
    }

    // Success, swap our new config in and free the old.
    self.deinit();
    self.* = new_config;
}

/// Call this once after you are done setting configuration. This
/// is idempotent but will waste memory if called multiple times.
pub fn finalize(self: *Config) !void {
    // The theme read below decides it; an earlier finalize's is stale.
    self._undecodable_theme = null;
    const alloc = self._arena.?.allocator();

    // We always load the theme first because it may set other fields
    // in our config.
    if (self.theme) |*theme| {
        try theme.finalize(alloc);
        const different = !std.mem.eql(u8, theme.light, theme.dark);

        // Warning: loadTheme will deinit our existing config and replace
        // it so all memory from self prior to this point will be freed.
        try self.loadTheme(theme.*);

        // If we have different light vs dark mode themes, disable
        // window-theme = auto since that breaks it.
        if (different) {
            // This setting doesn't make sense with different light/dark themes
            // because it'll force the theme based on the Ghostty theme.
            if (self.@"window-theme" == .auto) self.@"window-theme" = .system;

            // Mark that we use a conditional theme
            self._conditional_set.insert(.theme);
        }
    }

    // Used for a variety of defaults. See the function docs as well the
    // specific variable use sites for more details.
    const probable_cli = probableCliEnvironment();

    // If we have a font-family set and don't set the others, default
    // the others to the font family. This way, if someone does
    // --font-family=foo, then we try to get the stylized versions of
    // "foo" as well.
    if (self.@"font-family".count() > 0) {
        const fields = &[_][]const u8{
            "font-family-bold",
            "font-family-italic",
            "font-family-bold-italic",
        };
        inline for (fields) |field| {
            if (@field(self, field).count() == 0) {
                @field(self, field) = try self.@"font-family".clone(alloc);
            }
        }
    }

    // Prevent setting TERM to an empty string
    if (self.term.len == 0) {
        // HACK: See comment above at definition
        self.term = "xterm-ghostty";
    }

    // `default-profile`, and on Windows the automatic default when neither
    // it nor a layer set `command`.
    try pane_launch.finalize(self);

    // The default for the working directory depends on the system.
    var wd: WorkingDirectory = self.@"working-directory" orelse if (probable_cli)
        .inherit
    else
        .home;

    // If we are missing either a command or home directory, we need
    // to look up defaults which is kind of expensive. We only do this
    // on desktop.
    if ((comptime !builtin.target.cpu.arch.isWasm()) and
        (comptime !builtin.is_test))
    {
        if (self.command == null or wd == .home) command: {
            // First look up the command using the SHELL env var if needed.
            if (self.command) |cmd| {
                // The automatic default logged its own line where it was
                // chosen (`pane_launch.finalize`).
                if (self._launch.command_from != .automatic) log.info("shell src=config value={f}", .{cmd.redacted()});
            } else shell_env: {
                // Windows shell resolution is handled explicitly below so that
                // an unset `command` consistently follows pwsh, then Windows
                // PowerShell, then cmd.exe (never WSL).
                if (builtin.os.tag == .windows) break :shell_env;

                // If we were launched from the desktop, our SHELL env var
                // will represent our SHELL at login time. We only want to
                // read from SHELL if we're in a probable CLI environment.
                if (!probable_cli) break :shell_env;

                if (global.environ().getAlloc(alloc, "SHELL")) |value| {
                    log.info("default shell source=env value={f}", .{internal_os.redact.bytes(value)});

                    const copy = try alloc.dupeSentinel(u8, value, 0);
                    self.command = .{ .shell = copy };

                    // If we don't need the working directory, then we can exit now.
                    if (wd != .home) break :command;
                } else |_| {}
            }

            switch (builtin.target.os.tag) {
                .windows => {
                    if (wd == .home and !windows_shell.isWslLaunch(self.command.?)) {
                        var environ_map = try global.environMap();
                        defer environ_map.deinit();
                        var buf: [std.fs.max_path_bytes]u8 = undefined;
                        if (try internal_os.home(global.io(), &environ_map, &buf)) |home| {
                            wd = .{ .path = try alloc.dupe(u8, home) };
                        } else {
                            wd = .inherit;
                        }
                    }
                },

                else => {
                    // We need the passwd entry for the remainder
                    const pw = try internal_os.passwd.get(alloc);
                    if (self.command == null) {
                        if (pw.shell) |sh| {
                            log.info("default shell src=passwd value={f}", .{internal_os.redact.bytes(sh)});
                            self.command = .{ .shell = sh };
                        }
                    }

                    if (wd == .home) {
                        if (pw.home) |home| {
                            log.info("default working directory src=passwd value={f}", .{internal_os.redact.bytes(home)});
                            wd = .{ .path = home };
                        } else {
                            wd = .inherit;
                        }
                    }

                    if (self.command == null) {
                        log.warn("no default shell found, will default to using sh", .{});
                    }
                },
            }
        }
    }
    try wd.finalize(alloc);
    self.@"working-directory" = wd;

    // Canonicalize the deprecated GTK alias onto the Windows-facing key.
    if (self.@"single-instance" == GtkSingleInstance.default and
        self.@"gtk-single-instance" != GtkSingleInstance.default)
    {
        self.@"single-instance" = self.@"gtk-single-instance";
    }

    // Apprt-specific defaults
    switch (self.@"single-instance") {
        .true, .false => {},

        // For detection, we assume single instance unless we're
        // in a CLI environment, then we disable single instance.
        .detect => self.@"single-instance" = if (probable_cli)
            .false
        else
            .true,
    }
    self.@"gtk-single-instance" = self.@"single-instance";

    // Default our click interval
    if (self.@"click-repeat-interval" == 0 and
        (comptime !builtin.is_test))
    {
        self.@"click-repeat-interval" = internal_os.clickInterval() orelse 500;
    }

    // Clamp our mouse scroll multiplier
    self.@"mouse-scroll-multiplier".precision = @min(10_000.0, @max(0.01, self.@"mouse-scroll-multiplier".precision));
    self.@"mouse-scroll-multiplier".discrete = @min(10_000.0, @max(0.01, self.@"mouse-scroll-multiplier".discrete));

    // Clamp our split opacity
    self.@"unfocused-split-opacity" = @min(1.0, @max(0.15, self.@"unfocused-split-opacity"));

    // Clamp our contrast
    self.@"minimum-contrast" = @min(21, @max(1, self.@"minimum-contrast"));

    self.@"window-save-state-scrollback" = @min(
        self.@"window-save-state-scrollback",
        window_save_state_scrollback_max_lines,
    );

    // Minimum window size
    if (self.@"window-width" > 0) self.@"window-width" = @max(10, self.@"window-width");
    if (self.@"window-height" > 0) self.@"window-height" = @max(4, self.@"window-height");

    // We warn when the quit-after-last-window-closed-delay is set to a very
    // short value because it can cause Ghostty to quit before the first
    // window is even shown.
    if (self.@"quit-after-last-window-closed-delay") |duration| {
        if (duration.duration < 5 * std.time.ns_per_s) {
            log.warn(
                "quit-after-last-window-closed-delay is set to a very short value ({f}), which might cause problems",
                .{duration},
            );
        }
    }

    // We can't set this as a struct default because our config is
    // loaded in environments where a build config isn't available.
    if (self.@"auto-update-channel" == null) {
        self.@"auto-update-channel" = build_config.release_channel;
    }

    self.@"faint-opacity" = std.math.clamp(self.@"faint-opacity", 0.0, 1.0);

    // Finalize key remapping set for efficient lookups
    self.@"key-remap".finalize();
}

/// What `-e` with `command` sets: the command, and the settings it implies
/// (see `initial-command`). This is the one place those settings are
/// written: the parse calls it when `-e` has a command, and
/// `pane_launch.finalizeECommand` calls it to apply `-e` again over the files
/// read after the command line, so both give the same values.
pub fn applyECommand(self: *Config, command: []const [:0]const u8) void {
    self.@"initial-command" = .{ .direct = command };
    self.@"single-instance" = .false;
    self.@"gtk-single-instance" = .false;
    self.@"quit-after-last-window-closed" = true;
    self.@"quit-after-last-window-closed-delay" = null;
    if (self.@"shell-integration" != .none) {
        self.@"shell-integration" = .detect;
    }
}

/// Load `text` as one config file and finalize it, as a real load does.
fn testLoadProfileText(alloc: Allocator, text: []const u8) !Config {
    var cfg = try Config.default(alloc);
    errdefer cfg.deinit();
    var reader: std.Io.Reader = .fixed(text);
    try cfg.loadReader(alloc, &reader, "C:\\noctty-test\\config.ghostty");
    try cfg.finalize();
    return cfg;
}

/// The config as `+show-config` writes it (only the changed keys).
fn testFormatChanged(alloc: Allocator, cfg: *const Config) ![]u8 {
    var buf: std.Io.Writer.Allocating = .init(alloc);
    errdefer buf.deinit();
    const FileFormatter = @import("formatter_file.zig").FileFormatter;
    try buf.writer.print("{f}", .{FileFormatter{ .alloc = alloc, .config = cfg, .changed = true }});
    return try buf.toOwnedSlice();
}

test "link and quick-select values load from a config file as written, and read back as they are formatted" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var cfg = try testLoadProfileText(alloc,
        \\link = ^foo\d+$
        \\link = "^bar\d+ "
        \\link = "".*""
        \\quick-select-patterns = "C:\\\w+"
        \\quick-select-alphabet = "ab "
        \\
    );
    defer cfg.deinit();

    var formatted: std.Io.Writer.Allocating = .init(alloc);
    defer formatted.deinit();
    try formatterpkg.formatEntry(RepeatableLink, "link", cfg.link, &formatted.writer);
    try formatterpkg.formatEntry(QuickSelectPatterns, "quick-select-patterns", cfg.@"quick-select-patterns", &formatted.writer);
    try formatterpkg.formatEntry(QuickSelectAlphabet, "quick-select-alphabet", cfg.@"quick-select-alphabet", &formatted.writer);
    var again = try testLoadProfileText(alloc, formatted.written());
    defer again.deinit();

    for ([_]*const Config{ &cfg, &again }) |loaded| {
        const links = loaded.link.links.items;
        try testing.expectEqual(@as(usize, 3), links.len);
        try testing.expectEqualStrings("^foo\\d+$", links[0].regex);
        try testing.expectEqualStrings("^bar\\d+ ", links[1].regex);
        try testing.expectEqualStrings("\".*\"", links[2].regex);
        const patterns = loaded.@"quick-select-patterns".list.items;
        try testing.expectEqual(@as(usize, 1), patterns.len);
        try testing.expectEqualStrings("C:\\\\\\w+", patterns[0]);
        try testing.expectEqualStrings("ab ", loaded.@"quick-select-alphabet".value);
    }
}

test "link and quick-select patterns fit the loader at the byte limit" {
    const alloc = std.testing.allocator;
    const max = cli_args.LineIterator.max_line_len;
    const bare = "link=" ++ &@as([max - "link=".len]u8, @splat('x'));
    const quoted = "quick-select-patterns=\" " ++ &@as([max - "quick-select-patterns=\" \"".len]u8, @splat('y')) ++ "\"";
    var cfg = try testLoadProfileText(alloc, bare ++ "\n" ++ quoted ++ "\n");
    defer cfg.deinit();
    try std.testing.expectEqual(@as(usize, 1), cfg.link.links.items.len);
    try std.testing.expectEqual(@as(usize, 1), cfg.@"quick-select-patterns".list.items.len);
    const formatted = try testFormatChanged(alloc, &cfg);
    defer alloc.free(formatted);
    var again = try testLoadProfileText(alloc, formatted);
    defer again.deinit();
    try std.testing.expect(cfg.link.equal(again.link));
    try std.testing.expect(cfg.@"quick-select-patterns".equal(again.@"quick-select-patterns"));

    // A literal line feed has no single-line literal representation.
    var out: std.Io.Writer.Allocating = .init(alloc);
    defer out.deinit();
    try std.testing.expectError(error.InvalidRegexLine, writeRegexEntry(formatterpkg.entryFormatter("link", &out.writer), "[a\n]"));
    // These fit only without quotes, where the reader would strip bytes.
    const middle = &@as([max - "link=".len - 2]u8, @splat('x'));
    for ([_][]const u8{ " " ++ middle ++ "x", "x" ++ middle ++ " ", "x" ++ middle ++ "\r", "\"" ++ middle ++ "\"" }) |pattern| {
        try std.testing.expectError(error.InvalidRegexLine, writeRegexEntry(formatterpkg.entryFormatter("link", &out.writer), pattern));
    }
    try std.testing.expectEqual(@as(usize, 0), out.written().len);
}

test "windows-opengl-driver defaults to system and accepts only explicit provider names" {
    const alloc = std.testing.allocator;
    var defaults = try Config.default(alloc);
    defer defaults.deinit();
    try std.testing.expect(defaults.@"windows-opengl-driver" == .system);

    var mesa = try testLoadProfileText(alloc, "windows-opengl-driver = mesa\n");
    defer mesa.deinit();
    try std.testing.expect(mesa.@"windows-opengl-driver" == .mesa);
    const text = try testFormatChanged(alloc, &mesa);
    defer alloc.free(text);
    try std.testing.expect(std.mem.indexOf(u8, text, "windows-opengl-driver = mesa") != null);

    var invalid = try testLoadProfileText(alloc, "windows-opengl-driver = .\\opengl32.dll\n");
    defer invalid.deinit();
    try std.testing.expect(invalid.@"windows-opengl-driver" == .system);
    for (invalid._diagnostics.list.items) |diag| {
        if (std.mem.eql(u8, diag.key, "windows-opengl-driver")) return;
    }
    return error.MissingDriverDiagnostic;
}

/// The user profile example of the design (discussion #529, VS 18), plus
/// values that a Windows command line holds and a loader must not touch.
const test_profile_text =
    \\profile-name = vs18-cmd: Developer Command Prompt for VS 18
    \\profile-command = vs18-cmd: cmd.exe /k "C:\Program Files\Microsoft Visual Studio\18\Community\Common7\Tools\VsDevCmd.bat" -startdir=none -arch=x64 -host_arch=x64
    \\
    \\profile-name = vs18-ps: Developer PowerShell for VS 18
    \\profile-command = vs18-ps: powershell.exe -NoExit -Command "&{Import-Module 'C:\Program Files\Microsoft Visual Studio\18\Community\Common7\Tools\Microsoft.VisualStudio.DevShell.dll'; Enter-VsDevShell 1234abcd -SkipAutomaticLocation -DevCmdArguments '-arch=x64 -host_arch=x64'}"
    \\
    \\profile-name = py312: Python 3.12
    \\profile-command = py312: cmd.exe
    \\profile-working-directory = py312: ~/src
    \\profile-env = py312: PATH=C:\Python312;C:\Python312\Scripts;%PATH%
    \\profile-command = quoting: cmd.exe /k ""C:\Tools Dir\init.cmd" "some arg"" & echo "a&b" %USERPROFILE%\x\
    \\profile-working-directory = quoting: "%USERPROFILE%\a b\"
    \\profile-env = quoting: WEIRD="quoted" \back\slash\ 100%
    \\
;

test "profile keys keep every value exactly as written and format back to the same lines" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const long_arg = &@as([320]u8, @splat('x'));
    const long_line = "profile-command = long: tool.exe " ++ long_arg ++ "\n";
    const text = test_profile_text ++ long_line;

    var cfg = try testLoadProfileText(alloc, text);
    defer cfg.deinit();
    // On a build without these keys, each line is an unknown-field problem.
    for (cfg._diagnostics.list.items) |diag| std.debug.print("unexpected diagnostic: {s}: {s}\n", .{ diag.key, diag.message });
    try testing.expect(cfg._diagnostics.empty());

    const formatted = try testFormatChanged(alloc, &cfg);
    defer alloc.free(formatted);
    // Every profile line comes back byte for byte, in first-seen order, with
    // `name = id: value` spacing (the original lines already use it).
    var last: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0 or !std.mem.startsWith(u8, line, "profile-command")) continue;
        const found = std.mem.indexOf(u8, formatted, line) orelse {
            std.debug.print("missing line: {s}\n", .{line});
            return error.TestExpectedEqual;
        };
        try testing.expect(found >= last);
        last = found;
    }
    lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (std.mem.indexOf(u8, formatted, line) == null) {
            std.debug.print("missing line: {s}\n", .{line});
            return error.TestExpectedEqual;
        }
    }

    // And the formatted text loads back into the same configuration.
    var again = try testLoadProfileText(alloc, formatted);
    defer again.deinit();
    try testing.expect(again._diagnostics.empty());
    const reformatted = try testFormatChanged(alloc, &again);
    defer alloc.free(reformatted);
    try testing.expectEqualStrings(formatted, reformatted);
}

test "profile keys: a line of the longest length the reader takes formats to a line it takes" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const max = cli.args.LineIterator.max_line_len;
    const fill = struct {
        fn line(comptime head: []const u8, comptime byte: u8, comptime tail: []const u8) []const u8 {
            return head ++ &@as([max - head.len - tail.len]u8, @splat(byte)) ++ tail;
        }
    }.line;
    // Each line is exactly `max` bytes as written, without the optional
    // spaces; written back with them it would be 3 bytes too long.
    const long_lines = comptime [_][]const u8{
        fill("profile-command=long:tool.exe ", 'c', ""),
        fill("profile-name=long:", 'n', ""),
        fill("profile-name=quoted:\" ", 'q', "\""),
        fill("profile-working-directory=long:C:\\", 'd', ""),
        fill("profile-env=long:LONGVAR=", 'v', ""),
    };
    const text = comptime text: {
        var text: []const u8 = "profile-command = quoted: q.exe\n";
        for (long_lines) |line| text = text ++ line ++ "\n";
        break :text text;
    };
    for (long_lines) |line| try testing.expectEqual(max, line.len);

    var cfg = try testLoadProfileText(alloc, text);
    defer cfg.deinit();
    try testExpectNoProblems(&cfg);
    try testing.expectEqual(@as(usize, max - "profile-name=quoted:\" ".len), cfg.@"profile-name".get("quoted").?.len);

    const formatted = try testFormatChanged(alloc, &cfg);
    defer alloc.free(formatted);
    var lines = std.mem.splitScalar(u8, formatted, '\n');
    while (lines.next()) |line| try testing.expect(line.len <= max);
    // A short line keeps the usual spacing.
    try testing.expect(std.mem.indexOf(u8, formatted, "profile-command = quoted: q.exe\n") != null);

    var again = try testLoadProfileText(alloc, formatted);
    defer again.deinit();
    try testExpectNoProblems(&again);
    try testing.expect(cfg.@"profile-command".equal(again.@"profile-command"));
    try testing.expect(cfg.@"profile-name".equal(again.@"profile-name"));
    try testing.expect(cfg.@"profile-working-directory".equal(again.@"profile-working-directory"));
    try testing.expect(cfg.@"profile-env".equal(again.@"profile-env"));
    try testing.expectEqual(@as(usize, 2), again.@"profile-command".count());
}

test "default-profile, profile-order and profile-hidden load and format back" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const text =
        \\profile-command = vs18-cmd: cmd.exe /k init.cmd
        \\default-profile = vs18-cmd
        \\profile-order = vs18-cmd
        \\profile-order = pwsh
        \\profile-hidden = wsl:docker-desktop
        \\profile-hidden = ssh:Prod
        \\
    ;
    var cfg = try testLoadProfileText(alloc, text);
    defer cfg.deinit();
    // On a build without these keys, each line is an unknown-field problem.
    for (cfg._diagnostics.list.items) |diag| std.debug.print("unexpected diagnostic: {s}: {s}\n", .{ diag.key, diag.message });
    try testing.expect(cfg._diagnostics.empty());
    const formatted = try testFormatChanged(alloc, &cfg);
    defer alloc.free(formatted);
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (line.len == 0) continue;
        if (std.mem.indexOf(u8, formatted, line) == null) {
            std.debug.print("missing line: {s}\n", .{line});
            return error.TestExpectedEqual;
        }
    }
    // An empty value clears each.
    var cleared = try testLoadProfileText(alloc, text ++ "default-profile =\nprofile-order =\nprofile-hidden =\n");
    defer cleared.deinit();
    try testing.expect(cleared.@"default-profile" == null);
    try testing.expectEqual(@as(usize, 0), cleared.@"profile-order".list.items.len);
    try testing.expectEqual(@as(usize, 0), cleared.@"profile-hidden".list.items.len);
}

/// Load `files` (name, text), the first as the main config, through the real
/// file reader and include order, and finalize, as a real load does.
fn testLoadProfileFiles(alloc: Allocator, dir: std.Io.Dir, files: []const [2][]const u8) !Config {
    for (files) |file| try dir.writeFile(std.testing.io, .{ .sub_path = file[0], .data = file[1] });
    const path = try dir.realPathFileAlloc(std.testing.io, files[0][0], alloc);
    defer alloc.free(path);
    var cfg = try Config.default(alloc);
    errdefer cfg.deinit();
    try cfg.loadFile(alloc, path);
    try cfg.loadRecursiveFiles(alloc);
    try cfg.finalize();
    return cfg;
}

fn testExpectNoProblems(cfg: *const Config) !void {
    for (cfg._diagnostics.list.items) |diag| std.debug.print("unexpected diagnostic: {s}: {s}\n", .{ diag.key, diag.message });
    try std.testing.expect(cfg._diagnostics.empty());
}

test "profile keys: removing a profile removes it whole, across includes" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();

    // An include is read after the file that names it: `team` defines `a`,
    // `b` and `old`; `other` (read next) adds a field for `old`; `mine`
    // renames `a`, removes `b` and `old`, adds `c`. Removing `old` takes the
    // field a file read before the removal added with it, with no problem.
    var cfg = try testLoadProfileFiles(alloc, tmp.dir, &.{
        .{
            "main.ghostty",
            \\profile-command = early: early.exe
            \\config-file = team.ghostty
            \\config-file = other.ghostty
            \\config-file = mine.ghostty
            \\
        },
        .{
            "team.ghostty",
            \\profile-command = a: one.exe
            \\profile-name = a: First
            \\profile-command = b: two.exe
            \\profile-env = b: TOKEN=secret
            \\profile-command = old: old.exe
            \\profile-working-directory = old: C:\old
            \\
        },
        .{
            "other.ghostty",
            \\profile-name = old: Old one
            \\profile-env = old: A=1
            \\
        },
        .{
            "mine.ghostty",
            \\profile-name = A: Renamed
            \\profile-command = b:
            \\profile-command = old:
            \\profile-command = c: three.exe
            \\
        },
    });
    defer cfg.deinit();
    try testExpectNoProblems(&cfg);
    try testing.expectEqualStrings("one.exe", cfg.@"profile-command".get("a").?);
    try testing.expectEqualStrings("Renamed", cfg.@"profile-name".get("a").?);
    try testing.expect(cfg.@"profile-command".get("b") == null);
    try testing.expect(cfg.@"profile-command".get("old") == null);
    // Removed profiles keep their slots and their fields, dormant.
    try testing.expectEqualStrings("Old one", cfg.@"profile-name".get("old").?);

    // `+show-config` writes the removals, and what it writes loads back into
    // an equal configuration.
    const formatted = try testFormatChanged(alloc, &cfg);
    defer alloc.free(formatted);
    try testing.expect(std.mem.indexOf(u8, formatted, "profile-command = b:\n") != null);
    try testing.expect(std.mem.indexOf(u8, formatted, "profile-command = old:\n") != null);
    try testing.expect(std.mem.indexOf(u8, formatted, "two.exe") == null);
    // Order follows each id's first `profile-command` line.
    const order = [_][]const u8{ "= early:", "= a:", "= b:", "= old:", "= c:" };
    var last: usize = 0;
    for (order) |needle| {
        const at = std.mem.indexOf(u8, formatted, needle).?;
        try testing.expect(at >= last);
        last = at;
    }
    var again = try testLoadProfileText(alloc, formatted);
    defer again.deinit();
    try testExpectNoProblems(&again);
    try testing.expect(again.@"profile-command".equal(cfg.@"profile-command"));
    try testing.expect(again.@"profile-env".equal(cfg.@"profile-env"));
    var copy = try cfg.clone(alloc);
    defer copy.deinit();
    try testing.expect(copy.@"profile-command".equal(cfg.@"profile-command"));
    try testing.expect(copy.@"profile-command".get("old") == null);
}

test "profile keys: an empty profile-command removes what came before, and a definition brings a profile back" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var cfg = try testLoadProfileText(alloc,
        \\profile-command = a: one.exe
        \\profile-name = a: A
        \\profile-command = b: two.exe
        \\profile-command =
        \\profile-command = z: zed.exe
        \\profile-env = a: MODE=dormant
        \\
    );
    defer cfg.deinit();
    try testExpectNoProblems(&cfg);
    try testing.expect(cfg.@"profile-command".get("a") == null);
    try testing.expect(cfg.@"profile-command".get("b") == null);
    try testing.expectEqualStrings("zed.exe", cfg.@"profile-command".get("z").?);

    // A later definition of `a` brings it back in its first place, with the
    // fields it had and the one added while it was removed.
    var back = try testLoadProfileText(alloc,
        \\profile-command = a: one.exe
        \\profile-name = a: A
        \\profile-command = b: two.exe
        \\profile-command =
        \\profile-command = z: zed.exe
        \\profile-env = a: MODE=dormant
        \\profile-command = a: again.exe
        \\
    );
    defer back.deinit();
    try testExpectNoProblems(&back);
    const entries = back.@"profile-command".entries.items;
    try testing.expectEqualStrings("a", entries[0].id);
    try testing.expectEqualStrings("again.exe", back.@"profile-command".get("a").?);
    try testing.expectEqualStrings("A", back.@"profile-name".get("a").?);
    try testing.expectEqualStrings("dormant", back.@"profile-env".get("a").?.map.get("MODE").?);
    try testing.expect(!back.@"profile-command".equal(cfg.@"profile-command"));
}

test "profile keys: a line the loader refuses is reported at its line, without its value" {
    const testing = std.testing;
    const alloc = testing.allocator;
    const Case = struct { line: []const u8, key: []const u8, message: []const u8, hidden: ?[]const u8 };
    const cases = [_]Case{
        .{ .line = "profile-command = C:\\Tools\\x.exe", .key = "profile-command", .message = "\"C:\" looks like a drive letter; start the line with a profile id: profile-command = <id>: C:\\...", .hidden = "Tools" },
        .{ .line = "profile-command = \"C:\\Program Files\\T\\t.exe\" --mode \"fast\"", .key = "profile-command", .message = "\"C:\" looks like a drive letter", .hidden = "fast" },
        .{ .line = "profile-working-directory = D:\\My Projects\\api", .key = "profile-working-directory", .message = "\"D:\" looks like a drive letter", .hidden = "Projects" },
        .{ .line = "profile-command = pwsh -File D:\\x.ps1", .key = "profile-command", .message = "the text before the first ':' is not a profile id", .hidden = "x.ps1" },
        .{ .line = "profile-env = PYTHONHOME=C:\\Python312", .key = "profile-env", .message = "the text before the first ':' is not a profile id", .hidden = "Python312" },
        .{ .line = "profile-command = caf\xc3\xa9: cmd.exe", .key = "profile-command", .message = "the text before the first ':' is not a profile id", .hidden = "caf" },
        .{ .line = "profile-command = CMD.EXE: x", .key = "profile-command", .message = "\"CMD.EXE\" names a detected profile or a reference word; choose another id", .hidden = null },
        .{ .line = "profile-command = pwsh: x", .key = "profile-command", .message = "\"pwsh\" names a detected profile or a reference word", .hidden = null },
        .{ .line = "profile-name = wsl:Ubuntu: X", .key = "profile-name", .message = "\"wsl\" is not a profile you defined", .hidden = "Ubuntu" },
        .{ .line = "profile-command = user:py: cmd.exe", .key = "profile-command", .message = "write the id without \"user:\"", .hidden = "cmd.exe" },
        .{ .line = "profile-command = d1: direct:cmd.exe", .key = "profile-command", .message = "\"d1\": direct: and shell: belong to command", .hidden = "cmd.exe" },
        .{ .line = "profile-command = p: \"\"", .key = "profile-command", .message = "\"p\" has no program to run", .hidden = null },
        .{ .line = "profile-env = e1: =s3cret", .key = "profile-env", .message = "\"e1\": a variable name is needed before the '='", .hidden = "s3cret" },
        .{ .line = "profile-command = tool.exe --token=abc", .key = "profile-command", .message = "needs a profile id and a ':' before the value (the value is not shown)", .hidden = "abc" },
        // Text in an ANSI code page (Windows-1252 here), for each key.
        .{ .line = "profile-command = jose: C:\\Users\\Jos\xe9\\tool.exe /k", .key = "profile-command", .message = "\"jose\": the line is not UTF-8; save the file as UTF-8 (the value is not shown)", .hidden = "tool.exe" },
        .{ .line = "profile-name = n: Pyth\xf6n", .key = "profile-name", .message = "\"n\": the line is not UTF-8", .hidden = "Pyth" },
        .{ .line = "profile-working-directory = w: C:\\Caf\xe9", .key = "profile-working-directory", .message = "\"w\": the line is not UTF-8", .hidden = "Caf" },
        .{ .line = "profile-env = e2: NAME=Gr\xfc\xdfe", .key = "profile-env", .message = "\"e2\": the line is not UTF-8", .hidden = "NAME" },
    };
    const body = comptime body: {
        var body: []const u8 = "";
        for (cases) |case| body = body ++ case.line ++ "\n";
        break :body body ++ "profile-command = ok: ok.exe\n";
    };
    // Theme files that exist, so `finalize` swaps in a config rebuilt by
    // replay before the conditional replay below.
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "light", .data = "background = #ffffff\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dark", .data = "background = #000000\n" });
    const light = try tmp.dir.realPathFileAlloc(std.testing.io, "light", alloc);
    defer alloc.free(light);
    const dark_theme = try tmp.dir.realPathFileAlloc(std.testing.io, "dark", alloc);
    defer alloc.free(dark_theme);
    const text = try std.fmt.allocPrint(alloc, "theme = light:{s},dark:{s}\n{s}", .{ light, dark_theme, body });
    defer alloc.free(text);

    var cfg = try testLoadProfileText(alloc, text);
    defer cfg.deinit();
    // A conditional state change rebuilds the config by replay: each problem
    // is there once, at its line, in both.
    var dark = (try cfg.changeConditionalState(.{ .theme = .dark })).?;
    defer dark.deinit();
    for ([_]*const Config{ &cfg, &dark }) |config| {
        var found: usize = 0;
        for (config._diagnostics.list.items) |diag| {
            if (!std.mem.startsWith(u8, diag.key, "profile-")) continue;
            const case = cases[found];
            try testing.expectEqualStrings(case.key, diag.key);
            testing.expect(std.mem.startsWith(u8, diag.message, case.message)) catch |err| {
                std.debug.print("line {d}: {s}\n", .{ found + 2, diag.message });
                return err;
            };
            if (case.hidden) |hidden| try testing.expect(std.mem.indexOf(u8, diag.message, hidden) == null);
            try testing.expectEqualStrings("C:\\noctty-test\\config.ghostty", diag.location.file.path);
            try testing.expectEqual(found + 2, diag.location.file.line);
            found += 1;
        }
        try testing.expectEqual(cases.len, found);
        // What was refused is gone; what was valid stays.
        try testing.expectEqual(@as(usize, 1), config.@"profile-command".count());
        try testing.expectEqualStrings("ok.exe", config.@"profile-command".get("ok").?);
        try testing.expectEqual(@as(usize, 0), config.@"profile-name".count());
    }
}

test "editor-command: a refused line is a config problem that quotes nothing, and the accepted value stays" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const exe = try @import("editor_command.zig").testProgram(alloc, tmp.dir, "editor.exe");
    defer alloc.free(exe);
    const accepted = try std.fmt.allocPrint(alloc, "\"{s}\" -g {{path}}:{{line}}:{{col}}", .{exe});
    defer alloc.free(accepted);
    const text = try std.fmt.allocPrint(alloc, "editor-command = {s}\n" ++
        "editor-command = C:\\Windows\\System32\\cmd.exe /c start secret-token {{path}}\n" ++
        "editor-command = code --token=hidden-value {{path}}\n" ++
        "editor-command = \"{s}\" --token=other-value\n", .{ accepted, exe });
    defer alloc.free(text);

    var cfg = try testLoadProfileText(alloc, text);
    defer cfg.deinit();
    const Want = struct { line: usize, message: []const u8 };
    const wants = [_]Want{
        .{ .line = 2, .message = "the program would run the file it is given" },
        .{ .line = 3, .message = "the program must be its full path on a local drive" },
        .{ .line = 4, .message = "the arguments need {path}" },
    };
    var found: usize = 0;
    for (cfg._diagnostics.list.items) |diag| {
        if (!std.mem.eql(u8, diag.key, "editor-command")) continue;
        if (found == wants.len) return error.TestUnexpectedDiagnostic;
        try testing.expectEqual(wants[found].line, diag.location.file.line);
        testing.expect(std.mem.startsWith(u8, diag.message, wants[found].message)) catch |err| {
            std.debug.print("line {d}: {s}\n", .{ wants[found].line, diag.message });
            return err;
        };
        for ([_][]const u8{ "secret-token", "hidden-value", "other-value", "editor.exe" }) |hidden| {
            try testing.expect(std.mem.indexOf(u8, diag.message, hidden) == null);
        }
        found += 1;
    }
    try testing.expectEqual(wants.len, found);

    // The first line stays in force, and formats back as written.
    const editor = cfg.@"editor-command" orelse return error.TestExpectedEditor;
    try testing.expectEqualStrings(exe, editor.argv[0]);
    const shown = try testFormatChanged(alloc, &cfg);
    defer alloc.free(shown);
    const line = try std.fmt.allocPrint(alloc, "editor-command = {s}\n", .{accepted});
    defer alloc.free(line);
    try testing.expect(std.mem.indexOf(u8, shown, line) != null);

    // Unset by default, and an empty value unsets it again.
    var defaults = try testLoadProfileText(alloc, "");
    defer defaults.deinit();
    try testing.expect(defaults.@"editor-command" == null);
    const cleared_text = try std.fmt.allocPrint(alloc, "editor-command = {s}\neditor-command =\n", .{accepted});
    defer alloc.free(cleared_text);
    var cleared = try testLoadProfileText(alloc, cleared_text);
    defer cleared.deinit();
    try testing.expect(cleared.@"editor-command" == null);
}

test "editor-command: a theme switch keeps the load's decision when the program disappears or returns" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    const exe = try @import("editor_command.zig").testProgram(alloc, tmp.dir, "editor.exe");
    defer alloc.free(exe);
    // Real themes exercise both the switch's replay and loadTheme's.
    const home = try tmp.dir.realPathFileAlloc(testing.io, ".", alloc);
    defer alloc.free(home);
    file_load.test_config_root = home;
    defer file_load.test_config_root = null;
    try tmp.dir.createDirPath(testing.io, "noctty/themes");
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "noctty/themes/light", .data = "background = #ffffff\n" });
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "noctty/themes/dark", .data = "background = #000000\n" });
    const text = try std.fmt.allocPrint(alloc, "theme = light:light,dark:dark\n" ++
        "editor-command = \"{s}\" -g {{path}}:{{line}}:{{col}}\n", .{exe});
    defer alloc.free(text);
    try tmp.dir.writeFile(testing.io, .{ .sub_path = "noctty/config.ghostty", .data = text });

    // The app installs a clone and frees the config that was loaded.
    var installed = installed: {
        var loaded = try Config.load(alloc);
        defer loaded.deinit();
        try testing.expectEqual(0xff, loaded.background.r);
        try testing.expect(loaded.@"editor-command" != null);
        break :installed try loaded.clone(alloc);
    };
    defer installed.deinit();
    try tmp.dir.rename("editor.exe", tmp.dir, "away.exe", testing.io);

    // A fresh load of the same input still checks the program on disk.
    var fresh = try Config.load(alloc);
    defer fresh.deinit();
    try testing.expect(fresh.@"editor-command" == null);
    try testing.expectEqual(1, fresh._diagnostics.list.items.len);
    try testing.expectEqualStrings("editor-command", fresh._diagnostics.list.items[0].key);
    try testing.expect(std.mem.startsWith(u8, fresh._diagnostics.list.items[0].message, "the program was not found"));

    var switched = (try installed.changeConditionalState(.{ .theme = .dark })) orelse return error.TestExpectedSwitch;
    defer switched.deinit();
    try testing.expectEqual(0, switched.background.r);
    const editor = switched.@"editor-command" orelse return error.TestExpectedEditor;
    try testing.expectEqual(3, editor.argv.len);
    try testing.expectEqualStrings(exe, editor.argv[0]);
    try testing.expectEqualStrings("{path}:{line}:{col}", editor.argv[2]);
    try testing.expect(switched._diagnostics.empty());

    // Nor should the refused line take effect just because the file is back.
    try tmp.dir.rename("away.exe", tmp.dir, "editor.exe", testing.io);
    var refused = (try fresh.changeConditionalState(.{ .theme = .dark })) orelse return error.TestExpectedSwitch;
    defer refused.deinit();
    try testing.expect(refused.@"editor-command" == null);
    try testing.expectEqual(1, refused._diagnostics.list.items.len);
    try testing.expectEqualStrings(fresh._diagnostics.list.items[0].message, refused._diagnostics.list.items[0].message);
    try testing.expectEqual(2, refused._diagnostics.list.items[0].location.file.line);
}

test "editor-command: the documented lines load through the config file reader, and one that lost its outer quotes says why" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(std.testing.io, "Microsoft VS Code");
    const code = try @import("editor_command.zig").testProgram(alloc, tmp.dir, "Microsoft VS Code/Code.exe");
    defer alloc.free(code);
    const zed = try @import("editor_command.zig").testProgram(alloc, tmp.dir, "zed.exe");
    defer alloc.free(zed);

    for ([_]struct { []const u8, []const u8, []const []const u8 }{
        // docs/windows.md's form: the program quoted, the placeholders not.
        .{ "editor-command = \"{exe}\" -g {path}:{line}:{col}\n", code, &.{ "-g", "{path}:{line}:{col}" } },
        // A line that starts and ends with a quote, in one more pair.
        .{ "editor-command = \"\"{exe}\" --goto \"{path}:{line}:{col}\"\"\n", code, &.{ "--goto", "{path}:{line}:{col}" } },
        .{ "editor-command = \"\"{exe}\" \"{path}\"\"\n", zed, &.{"{path}"} },
    }) |case| {
        const text = try std.mem.replaceOwned(u8, alloc, case[0], "{exe}", case[1]);
        defer alloc.free(text);
        var cfg = try testLoadProfileText(alloc, text);
        defer cfg.deinit();
        for (cfg._diagnostics.list.items) |diag| try testing.expect(!std.mem.eql(u8, diag.key, "editor-command"));
        const editor = cfg.@"editor-command" orelse return error.TestExpectedEditor;
        try testing.expectEqual(case[2].len + 1, editor.argv.len);
        try testing.expectEqualStrings(case[1], editor.argv[0]);
        for (case[2], editor.argv[1..]) |want, got| try testing.expectEqualStrings(want, got);
    }

    // Without that pair the reader takes the outer quotes off: the program
    // splits at its first space, or takes in the arguments, and the problem
    // says why. Which problem depends on where the test folder is (a space
    // in its path splits `zed.exe`'s too, and `C:\tools.exe dir\...` splits
    // into an `.exe` that is not there), so only the hint is checked.
    for ([_]struct { []const u8, []const u8 }{
        .{ "editor-command = \"{exe}\" --goto \"{path}:{line}:{col}\"\n", code },
        .{ "editor-command = \"{exe}\" \"{path}\"\n", zed },
    }) |case| {
        const text = try std.mem.replaceOwned(u8, alloc, case[0], "{exe}", case[1]);
        defer alloc.free(text);
        var cfg = try testLoadProfileText(alloc, text);
        defer cfg.deinit();
        try testing.expect(cfg.@"editor-command" == null);
        var found = false;
        for (cfg._diagnostics.list.items) |diag| {
            if (!std.mem.eql(u8, diag.key, "editor-command")) continue;
            try testing.expect(std.mem.indexOf(u8, diag.message, "starts and ends with a double quote loses that pair") != null);
            found = true;
        }
        try testing.expect(found);
    }
}

test "a config line longer than the reader takes is reported once and the next line loads" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // The longest line the reader takes, line ending excluded. Written out
    // (and only keys main has used) so this fails on main by its assertions:
    // there the long line silently ended the file.
    const max = 4094;
    // The line ends past the first 2048-byte read buffer and past the
    // second; a three-byte character crosses the limit.
    const prefix = "env = LONG=";
    const long_env = prefix ++ &@as([max - prefix.len - 2]u8, @splat('x')) ++ "\xe2\x82\xac";
    // Theme files that exist: `finalize` then swaps in a config rebuilt by
    // replay (`loadTheme`), which `changeConditionalState` replays again.
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "light", .data = "background = #ffffff\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dark", .data = "background = #000000\n" });
    const light = try tmp.dir.realPathFileAlloc(std.testing.io, "light", alloc);
    defer alloc.free(light);
    const dark_theme = try tmp.dir.realPathFileAlloc(std.testing.io, "dark", alloc);
    defer alloc.free(dark_theme);
    const text = try std.fmt.allocPrint(alloc, "theme = light:{s},dark:{s}\n" ++
        "env = BEFORE=1\n" ++
        long_env ++ "\n" ++
        "title = after the long line\n" ++
        "config-file = missing-include.ghostty\n", .{ light, dark_theme });
    defer alloc.free(text);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "main.ghostty", .data = text });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "main.ghostty", alloc);
    defer alloc.free(path);
    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    try cfg.loadFile(alloc, path);
    try cfg.loadRecursiveFiles(alloc);
    try cfg.finalize();
    var dark = (try cfg.changeConditionalState(.{ .theme = .dark })).?;
    defer dark.deinit();
    var light_again = (try dark.changeConditionalState(.{ .theme = .light })).?;
    defer light_again.deinit();
    for ([_]*const Config{ &cfg, &dark, &light_again }, 0..) |config, i| {
        var found: usize = 0;
        var include: usize = 0;
        for (config._diagnostics.list.items) |diag| {
            // A missing include's problem is the same kind of replay step.
            if (std.mem.startsWith(u8, diag.message, "error opening config-file")) include += 1;
            if (!std.mem.startsWith(u8, diag.message, "line is longer")) continue;
            try testing.expectEqualStrings("line is longer than 4094 bytes and was skipped", diag.message);
            try testing.expectEqualStrings(path, diag.location.file.path);
            try testing.expectEqual(@as(usize, 3), diag.location.file.line);
            found += 1;
        }
        testing.expectEqual(@as(usize, 1), found) catch |err| {
            std.debug.print("config {d}: {d} long-line problems\n", .{ i, found });
            return err;
        };
        try testing.expectEqual(@as(usize, 1), include);
        // The theme was applied, and the file's lines after it.
        try testing.expectEqual(@as(u8, if (i == 1) 0 else 0xff), config.background.r);
        // No part of the long line is applied, and the line after it is.
        try testing.expect(config.env.map.get("LONG") == null);
        try testing.expectEqualStrings("1", config.env.map.get("BEFORE").?);
        try testing.expectEqualStrings("after the long line", config.title.?);
    }

    // 4094 bytes is still read.
    const fits = prefix ++ &@as([max - prefix.len]u8, @splat('x'));
    var reader: std.Io.Reader = .fixed(fits ++ "\n");
    var ok = try Config.default(alloc);
    defer ok.deinit();
    try ok.loadReader(alloc, &reader, "C:\\noctty-test\\config.ghostty");
    try ok.finalize();
    try testing.expect(ok._diagnostics.empty());
    try testing.expectEqual(max - prefix.len, ok.env.map.get("LONG").?.len);
}

test "a theme file's problems are its own and are reported once, however the config is rebuilt" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;
    const alloc = testing.allocator;
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    // Three problems of the light theme: an over-long line (a problem that
    // is only a replay step), an unknown key and a refused profile line
    // (both parse problems of a line that is replayed).
    const long = "background = #" ++ &@as([cli.args.LineIterator.max_line_len - "background = #".len + 1]u8, @splat('1'));
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "light", .data = long ++ "\nforeground = #111111\n" ++
        "foo-bogus = 1\nprofile-command = C:\\Tools\\x.exe\n" });
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "dark", .data = "foreground = #eeeeee\n" });
    const light = try tmp.dir.realPathFileAlloc(std.testing.io, "light", alloc);
    defer alloc.free(light);
    const dark_theme = try tmp.dir.realPathFileAlloc(std.testing.io, "dark", alloc);
    defer alloc.free(dark_theme);
    // And one of the main file, which every config keeps.
    const text = try std.fmt.allocPrint(alloc, "theme = light:{s},dark:{s}\n" ++
        "config-file = missing-include.ghostty\n", .{ light, dark_theme });
    defer alloc.free(text);
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "main.ghostty", .data = text });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "main.ghostty", alloc);
    defer alloc.free(path);

    // Start light and start dark (a cold start in that mode), finalize twice
    // as `+validate-config` does, then switch back and forth, finalizing each
    // config again: each config has its own theme's problems once, whatever
    // came before it, and the replay log keeps only the main file's problem.
    for ([_]conditional.State{ .{ .theme = .light }, .{ .theme = .dark } }) |start| {
        var cfg = try Config.default(alloc);
        defer cfg.deinit();
        cfg._conditional_state = start;
        try cfg.loadFile(alloc, path);
        try cfg.loadRecursiveFiles(alloc);
        try cfg.finalize();
        try cfg.finalize();

        var configs: [5]Config = undefined;
        var made: usize = 0;
        defer for (configs[0..made]) |*config| config.deinit();
        configs[0] = try cfg.clone(alloc);
        made = 1;
        while (made < configs.len) : (made += 1) {
            const next: conditional.State = .{ .theme = switch (configs[made - 1]._conditional_state.theme) {
                .light => .dark,
                .dark => .light,
            } };
            configs[made] = (try configs[made - 1].changeConditionalState(next)).?;
            try configs[made].finalize();
        }
        for (configs[0..made], 0..) |*config, i| {
            const is_light = config._conditional_state.theme == .light;
            var long_line: usize = 0;
            var bogus: usize = 0;
            var profile: usize = 0;
            var include: usize = 0;
            for (config._diagnostics.list.items) |diag| {
                if (std.mem.startsWith(u8, diag.message, "error opening config-file")) {
                    include += 1;
                    continue;
                }
                try testing.expectEqualStrings(light, diag.location.file.path);
                if (std.mem.startsWith(u8, diag.message, "line is longer")) {
                    try testing.expectEqual(@as(usize, 1), diag.location.file.line);
                    long_line += 1;
                } else if (std.mem.eql(u8, diag.key, "foo-bogus")) {
                    try testing.expectEqual(@as(usize, 3), diag.location.file.line);
                    bogus += 1;
                } else if (std.mem.eql(u8, diag.key, "profile-command")) {
                    try testing.expectEqual(@as(usize, 4), diag.location.file.line);
                    profile += 1;
                } else return error.TestUnexpectedResult;
            }
            var steps: usize = 0;
            for (config._replay_steps.items) |step| {
                if (step == .diagnostic) steps += 1;
            }
            const want: usize = if (is_light) 1 else 0;
            testing.expect(long_line == want and bogus == want and profile == want and include == 1 and steps == 1) catch |err| {
                std.debug.print("start {s}, config {d} ({s}): long {d}, unknown {d}, profile {d}, include {d}, steps {d}\n", .{
                    @tagName(start.theme), i, @tagName(config._conditional_state.theme), long_line, bogus, profile, include, steps,
                });
                return err;
            };
            // The long line was skipped, the line after it read.
            try testing.expectEqual(@as(u8, if (is_light) 0x11 else 0xee), config.foreground.r);
        }
    }
}

/// The text of every unlabelled code block in the `## <heading>` section of
/// `docs/windows.md` (and its subsections), read from the checkout at test
/// time (`zig build test` runs from its root), joined in order.
fn testDocExamples(alloc: Allocator, comptime heading: []const u8, blocks: *usize) ![]u8 {
    const raw = std.Io.Dir.cwd().readFileAlloc(std.testing.io, "docs/windows.md", alloc, .limited(4 << 20)) catch |err| {
        std.debug.print("cannot read docs/windows.md from the current directory: {}\n", .{err});
        return err;
    };
    defer alloc.free(raw);
    // A checkout with CRLF line endings reads the same.
    const doc = try std.mem.replaceOwned(u8, alloc, raw, "\r\n", "\n");
    defer alloc.free(doc);
    const start = std.mem.indexOf(u8, doc, "\n## " ++ heading ++ "\n") orelse return error.TestUnexpectedResult;
    const end = std.mem.indexOfPos(u8, doc, start + 1, "\n## ") orelse doc.len;
    var rest = doc[start..end];
    var out: std.ArrayList(u8) = .empty;
    errdefer out.deinit(alloc);
    blocks.* = 0;
    while (std.mem.indexOf(u8, rest, "\n```")) |open| {
        const after = rest[open + 4 ..];
        const lang_end = std.mem.indexOfScalar(u8, after, '\n') orelse return error.TestUnexpectedResult;
        const body = after[lang_end + 1 ..];
        const close = std.mem.indexOf(u8, body, "\n```") orelse return error.TestUnexpectedResult;
        if (lang_end == 0) {
            try out.appendSlice(alloc, body[0 .. close + 1]);
            blocks.* += 1;
        }
        rest = body[close + 4 ..];
    }
    return try out.toOwnedSlice(alloc);
}

test "every example in the user profile docs loads with no problem" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var blocks: usize = 0;
    const text = try testDocExamples(alloc, "User profiles", &blocks);
    defer alloc.free(text);
    try testing.expect(blocks >= 7);
    // Read as a file in a folder that exists, since the `config-file`
    // example's paths are made absolute against it (the files it names are
    // not read: a load reads includes in a later step).
    var tmp = testing.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(std.testing.io, .{ .sub_path = "config.ghostty", .data = text });
    const path = try tmp.dir.realPathFileAlloc(std.testing.io, "config.ghostty", alloc);
    defer alloc.free(path);
    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    try cfg.loadFile(alloc, path);
    try cfg.finalize();
    try testExpectNoProblems(&cfg);
    for ([_][]const u8{ "py312", "vs19", "devps", "buildbox" }) |id| {
        try testing.expect(cfg.@"profile-command".get(id) != null);
    }
    try testing.expect(cfg.@"profile-command".get("legacy") == null);
    try testing.expectEqualStrings("Build Box (mine)", cfg.@"profile-name".get("buildbox").?);

    // The WezTerm example: the line splits into exactly the strings of the
    // Lua `args` it was written from.
    const argv = try windows_shell.splitWindowsCommandLine(alloc, cfg.@"profile-command".get("devps").?);
    defer {
        for (argv) |arg| alloc.free(arg);
        alloc.free(argv);
    }
    const want = [_][]const u8{ "pwsh.exe", "-NoLogo", "-NoExit", "-Command", "& { Import-Module \"C:/Tools/My Module.dll\" }" };
    try testing.expectEqual(want.len, argv.len);
    for (want, argv) |w, got| try testing.expectEqualStrings(w, got);
}

test "every example in the Visual Studio docs loads with no problem" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var blocks: usize = 0;
    const text = try testDocExamples(alloc, "Visual Studio developer shells", &blocks);
    defer alloc.free(text);
    try testing.expect(blocks >= 2);
    var cfg = try testLoadProfileText(alloc, text);
    defer cfg.deinit();
    try testExpectNoProblems(&cfg);
    try testing.expectEqual(VisualStudioProfiles.all, cfg.@"visual-studio-profiles");
    // `default-profile = vs:newest:cmd` found the (test) instance.
    try testing.expectEqualStrings("vs:6bb7cfd9:cmd", (pane_launch.defaultProfile(&cfg) orelse return error.TestUnexpectedResult).key);
}

test "a profile line without an id is a config problem that does not show the line" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var cfg = try testLoadProfileText(alloc,
        \\profile-env = API_KEY=secret
        \\profile-command = tool.exe --token=abc
        \\
    );
    defer cfg.deinit();
    const found = cfg._diagnostics.list.items;
    try testing.expectEqual(@as(usize, 2), found.len);
    for (found, [_][]const u8{ "profile-env", "profile-command" }) |got, key| {
        try testing.expectEqualStrings(key, got.key);
        try testing.expect(std.mem.startsWith(u8, got.message, "needs a profile id"));
        try testing.expect(std.mem.indexOf(u8, got.message, "secret") == null);
        try testing.expect(std.mem.indexOf(u8, got.message, "token") == null);
    }
}

/// Callback for src/cli/args.zig: true when `arg` is a command-line argument
/// that is not a field and was taken here. `parseManuallyHook` has already
/// recorded it for replay, so a rebuilt config takes it again.
pub fn consumeManuallyHook(
    self: *Config,
    alloc: Allocator,
    arg: []const u8,
    iter: anytype,
) !bool {
    return pane_launch.consume(self, alloc, arg, iter);
}

/// Record the result of the field parse on the argument parseManuallyHook
/// just saved. The editor's program is checked on disk, so parsing the same
/// text again on a theme switch could lose a good editor or accept a bad line.
pub fn parsedFieldHook(self: *Config, alloc: Allocator, key: []const u8, problem: ?cli.Diagnostic) Allocator.Error!void {
    if (!std.mem.eql(u8, key, "editor-command")) return;
    const arg = &self._replay_steps.items[self._replay_steps.items.len - 1].arg;
    if (problem) |diag| {
        // Keep the argument for origin.fileSteps and replay only the problem.
        arg.editor = .refused;
        try self._replay_steps.append(alloc, .{ .diagnostic = diag });
    } else if (self.@"editor-command") |editor| {
        const saved = try alloc.create(EditorCommand);
        saved.* = editor;
        arg.editor = .{ .accepted = saved };
    }
    // An empty value needs no record. Replaying it always resets the field.
}

/// Callback for src/cli/args.zig to allow us to handle special cases
/// like `--help` or `-e`. Returns "false" if the CLI parsing should halt.
pub fn parseManuallyHook(
    self: *Config,
    alloc: Allocator,
    arg: []const u8,
    iter: anytype,
) !bool {
    try pane_launch.note(self, alloc, arg, iter);

    if (builtin.os.tag == .windows and
        (std.ascii.eqlIgnoreCase(arg, "-Embedding") or std.ascii.eqlIgnoreCase(arg, "-ToastActivated")))
    {
        // COM's SCM appends -Embedding for local-server activation, after the
        // toast activator's -ToastActivated (src/apprt/win32_toast_activator.zig).
        // Both are process-mode markers, not user configuration fields.
        return false;
    }

    if (std.mem.eql(u8, arg, "-e")) {
        // Add the special -e marker. This prevents:
        // (1) config-file from adding args to the end (see #2908)
        // (2) dark/light theme from making this conditional
        try self._replay_steps.append(alloc, .{ .@"-e" = try cli.Location.fromIter(iter, alloc) });

        // Build up the command. We don't clean this up because we take
        // ownership in our allocator.
        var command: std.ArrayList([:0]const u8) = .empty;
        errdefer command.deinit(alloc);

        while (iter.next()) |param| {
            const copy = try alloc.dupeSentinel(u8, param, 0);
            try self._replay_steps.append(alloc, .{ .arg = .{
                .value = copy,
                .location = try cli.Location.fromIter(iter, alloc),
            } });
            try command.append(alloc, copy);
        }

        if (command.items.len == 0) {
            try self._diagnostics.append(alloc, .{
                .location = try cli.Location.fromIter(iter, alloc),
                .message = try alloc.printSentinel(
                    "missing command after {s}",
                    .{arg},
                    0,
                ),
            });

            return false;
        }

        // `-e` comes after any `--initial-command=` and `--single-instance=`
        // and wins over them, when it has a command: a refused `-e` changes
        // nothing.
        self._launch.initial_command_cli = null;
        self._launch.single_instance_cli = null;

        // See "initial-command" docs for the implied configurations and why.
        self._e_command = command.items;
        self.applyECommand(command.items);

        // Do not continue, we consumed everything.
        return false;
    }

    // Keep track of our input args for replay
    try self._replay_steps.append(
        alloc,
        .{ .arg = .{
            .value = try alloc.dupeSentinel(u8, arg, 0),
            .location = try cli.Location.fromIter(iter, alloc),
        } },
    );

    // If we didn't find a special case, continue parsing normally
    return true;
}

test "handoff embedding switch is consumed by Windows config parsing" {
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    var cfg = try Config.default(std.testing.allocator);
    defer cfg.deinit();
    var iter = try std.process.Args.IteratorGeneral(.{}).init(std.testing.allocator, "-Embedding");
    defer iter.deinit();
    try cli.args.parse(Config, std.testing.allocator, &cfg, &iter);
    try std.testing.expect(cfg._diagnostics.empty());
    try std.testing.expectEqual(@as(usize, 0), cfg._replay_steps.items.len);
}

test "a command line's notification flags are read byte for byte" {
    // The reference for the accessibility leaf's run-time check
    // (`Get-AccessibilitySaveLaunchVerdict`, EVIDENCE-TOAST-FOREGROUND in
    // docs/agents/log/test-harnesses.md): the same command lines, split as
    // `loadCliArgs` splits them (Zig's ArgIteratorWindows, the program name
    // dropped). Keys and values compare as bytes, so a soft hyphen or a
    // control character inside `false` leaves the default on, and `-` U+00AD
    // `e` is no `-e`: parsing goes on past it.
    if (builtin.os.tag != .windows) return error.SkipZigTest;
    const unicode = std.unicode;
    const Case = struct {
        line: []const u16,
        desktop: bool,
        clipboard_copy: bool,
        config_reload: bool,
    };
    const launch = "\"C:\\noctty\\noctty.exe\" --single-instance=false --class=noctty-accessibility-settings-save-0 --command=cmd.exe";
    // The literals convert at compile time, past the default branch quota.
    const cases = comptime cases: {
        @setEvalBranchQuota(100_000);
        break :cases [_]Case{
            .{ .line = unicode.utf8ToUtf16LeStringLiteral(launch ++ " --app-notifications=false --desktop-notifications=false"), .desktop = false, .clipboard_copy = false, .config_reload = false },
            .{ .line = unicode.utf8ToUtf16LeStringLiteral(launch ++ " --app-notifications=fa\u{00AD}lse --desktop-notifications=false"), .desktop = false, .clipboard_copy = true, .config_reload = true },
            .{ .line = unicode.utf8ToUtf16LeStringLiteral(launch ++ " --app-notifications=fa\x01lse --desktop-notifications=false"), .desktop = false, .clipboard_copy = true, .config_reload = true },
            .{ .line = unicode.utf8ToUtf16LeStringLiteral(launch ++ " --app-notifications=false --desktop-notifications=false -\u{00AD}e --app-notifications=true"), .desktop = false, .clipboard_copy = true, .config_reload = true },
            .{ .line = unicode.utf8ToUtf16LeStringLiteral(launch ++ " --app-notifications=false --desktop-notifications=false -e cmd.exe --app-notifications=true"), .desktop = false, .clipboard_copy = false, .config_reload = false },
            .{ .line = unicode.utf8ToUtf16LeStringLiteral("C:\\x\"y --app-notifications=false --desktop-notifications=false"), .desktop = true, .clipboard_copy = true, .config_reload = true },
        };
    };
    for (cases) |case| {
        var cfg = try Config.default(std.testing.allocator);
        defer cfg.deinit();
        var windows_iter = try std.process.Args.Iterator.Windows.init(std.testing.allocator, case.line);
        _ = windows_iter.next();
        var iter: cli.args.ArgsIterator(std.process.Args.Iterator.Windows) = .{ .iterator = windows_iter };
        defer iter.deinit();
        try cli.args.parse(Config, std.testing.allocator, &cfg, &iter);
        try std.testing.expectEqual(case.desktop, cfg.@"desktop-notifications");
        try std.testing.expectEqual(case.clipboard_copy, cfg.@"app-notifications".@"clipboard-copy");
        try std.testing.expectEqual(case.config_reload, cfg.@"app-notifications".@"config-reload");
    }
}

fn compatGtkTabsLocation(
    self: *Config,
    alloc: Allocator,
    key: []const u8,
    value: ?[]const u8,
) bool {
    _ = alloc;
    assert(std.mem.eql(u8, key, "gtk-tabs-location"));

    if (std.mem.eql(u8, value orelse "", "hidden")) {
        self.@"window-show-tab-bar" = .never;
        return true;
    }

    return false;
}

fn compatGtkSingleInstance(
    self: *Config,
    alloc: Allocator,
    key: []const u8,
    value: ?[]const u8,
) bool {
    _ = alloc;
    assert(std.mem.eql(u8, key, "gtk-single-instance"));

    if (std.mem.eql(u8, value orelse "", "desktop")) {
        self.@"single-instance" = .detect;
        self.@"gtk-single-instance" = .detect;
        return true;
    }

    return false;
}

fn compatCursorInvertFgBg(
    self: *Config,
    alloc: Allocator,
    key: []const u8,
    value_: ?[]const u8,
) bool {
    _ = alloc;
    assert(std.mem.eql(u8, key, "cursor-invert-fg-bg"));

    // We don't do anything if the value is unset, which is technically
    // not EXACTLY the same as prior behavior since it would fallback
    // to doing whatever cursor-color/cursor-text were set to, but
    // I don't want to store what that is separately so this is close
    // enough.
    //
    // Realistically, these fields were mutually exclusive so anyone
    // relying on that behavior should just upgrade to the new
    // cursor-color/cursor-text fields.
    const set = cli.args.parseBool(value_ orelse "t") catch return false;
    if (set) {
        self.@"cursor-color" = .@"cell-foreground";
        self.@"cursor-text" = .@"cell-background";
    }

    return true;
}

fn compatSelectionInvertFgBg(
    self: *Config,
    alloc: Allocator,
    key: []const u8,
    value_: ?[]const u8,
) bool {
    _ = alloc;
    assert(std.mem.eql(u8, key, "selection-invert-fg-bg"));

    const set = cli.args.parseBool(value_ orelse "t") catch return false;
    if (set) {
        self.@"selection-foreground" = .@"cell-background";
        self.@"selection-background" = .@"cell-foreground";
    }

    return true;
}

fn compatBoldIsBright(
    self: *Config,
    alloc: Allocator,
    key: []const u8,
    value_: ?[]const u8,
) bool {
    _ = alloc;
    assert(std.mem.eql(u8, key, "bold-is-bright"));

    const isset = cli.args.parseBool(value_ orelse "t") catch return false;
    if (isset) {
        self.@"bold-color" = .bright;
    }

    return true;
}

fn compatCopyOnSelect(
    self: *Config,
    alloc: Allocator,
    key: []const u8,
    value: ?[]const u8,
) bool {
    _ = alloc;
    assert(std.mem.eql(u8, key, "copy-on-select"));

    if (std.mem.eql(u8, value orelse "", "true")) {
        self.@"copy-on-select" = switch (builtin.target.os.tag) {
            .linux, .freebsd => .primary,
            else => .clipboard,
        };
        return true;
    }

    if (std.mem.eql(u8, value orelse "", "false")) {
        self.@"copy-on-select" = .none;
        return true;
    }

    return false;
}

/// Add a diagnostic message to the config with the given string.
/// This is always added with a location of "none".
pub fn addDiagnosticFmt(
    self: *Config,
    comptime fmt: []const u8,
    args: anytype,
) Allocator.Error!void {
    const alloc = self._arena.?.allocator();
    try self._diagnostics.append(alloc, .{
        .message = try alloc.printSentinel(
            fmt,
            args,
            0,
        ),
    });
}

/// Create a shallow copy of this config. This will share all the memory
/// allocated with the previous config but will have a new arena for
/// any changes or new allocations. The config should have `deinit`
/// called when it is complete.
///
/// Beware: these shallow clones are not meant for a long lifetime,
/// they are just meant to exist temporarily for the duration of some
/// modifications. It is very important that the original config not
/// be deallocated while shallow clones exist.
pub fn shallowClone(self: *const Config, alloc_gpa: Allocator) Config {
    var result = self.*;
    result._arena = .init(alloc_gpa);
    return result;
}

/// Create a copy of the metadata of this configuration but without
/// the actual values. Metadata includes conditional state.
pub fn cloneEmpty(
    self: *const Config,
    alloc_gpa: Allocator,
) Allocator.Error!Config {
    var result = try default(alloc_gpa);
    result._conditional_state = self._conditional_state;
    return result;
}

/// Create a copy of this configuration.
///
/// This will not re-read referenced configuration files and operates
/// purely in-memory.
pub fn clone(
    self: *const Config,
    alloc_gpa: Allocator,
) Allocator.Error!Config {
    // Start with an empty config
    var result = try self.cloneEmpty(alloc_gpa);
    errdefer result.deinit();
    const alloc_arena = result._arena.?.allocator();

    // Copy our values
    inline for (@typeInfo(Config).@"struct".field_names, @typeInfo(Config).@"struct".field_types) |field, field_type| {
        if (!@hasField(Key, field)) continue;
        @field(result, field) = try cloneValue(
            alloc_arena,
            field_type,
            @field(self, field),
        );
    }

    // Copy our diagnostics
    result._diagnostics = try self._diagnostics.clone(alloc_arena);
    // An app config is installed as a clone: keep what the load decided of
    // the launch and where each profile line was read, which the problems,
    // Settings and New Elevated Window read.
    result._launch = try self._launch.clone(alloc_arena);
    if (self._e_command) |words| {
        const copy = try alloc_arena.alloc([:0]const u8, words.len);
        for (words, copy) |word, *slot| slot.* = try alloc_arena.dupeSentinel(u8, word, 0);
        result._e_command = copy;
    }
    if (self._undecodable_file) |skipped| result._undecodable_file = try alloc_arena.dupeSentinel(u8, skipped, 0);
    if (self._undecodable_theme) |skipped| result._undecodable_theme = try alloc_arena.dupeSentinel(u8, skipped, 0);

    // Preserve our replay steps. We copy them exactly to also preserve
    // the exact conditionals required for some steps.
    try result._replay_steps.ensureTotalCapacity(
        alloc_arena,
        self._replay_steps.items.len,
    );
    for (self._replay_steps.items) |item| {
        result._replay_steps.appendAssumeCapacity(
            try item.clone(alloc_arena),
        );
    }
    assert(result._replay_steps.items.len == self._replay_steps.items.len);

    // Copy the conditional set
    result._conditional_set = self._conditional_set;

    return result;
}

fn cloneValue(
    alloc: Allocator,
    comptime T: type,
    src: T,
) Allocator.Error!T {
    // Do known named types first
    switch (T) {
        []const u8 => return try alloc.dupe(u8, src),
        [:0]const u8 => return try alloc.dupeSentinel(u8, src, 0),

        else => {},
    }

    // If we're a type that can have decls and we have clone, then
    // call clone and be done.
    const t = @typeInfo(T);
    if (t == .@"struct" or t == .@"enum" or t == .@"union") {
        if (@hasDecl(T, "clone")) return try src.clone(alloc);
    }

    // Back into types of types
    switch (t) {
        inline .bool,
        .int,
        .float,
        .@"enum",
        .@"union",
        => return src,

        .optional => |info| return try cloneValue(
            alloc,
            info.child,
            src orelse return null,
        ),

        .@"struct" => |info| {
            // Packed structs we can return directly as copies.
            assert(info.layout == .@"packed");
            return src;
        },

        else => {
            @compileLog(T);
            @compileError("unsupported field type");
        },
    }
}

/// Returns an iterator that goes through each changed field from
/// old to new. The order of old or new do not matter.
pub fn changeIterator(old: *const Config, new: *const Config) ChangeIterator {
    return .{
        .old = old,
        .new = new,
    };
}

/// Returns true if the given key has changed from old to new. This
/// requires the key to be comptime known to make this more efficient.
pub fn changed(self: *const Config, new: *const Config, comptime key: Key) bool {
    // Get the field at comptime
    const field = comptime field: {
        const fields = @typeInfo(Config).@"struct".field_names;
        for (fields) |field_name| {
            if (!@hasField(Key, field_name)) continue;
            if (@field(Key, field_name) == key) {
                break :field field_name;
            }
        }

        unreachable;
    };

    const old_value = @field(self, field);
    const new_value = @field(new, field);
    return !deepEqual(@FieldType(Config, field), old_value, new_value);
}

/// This yields a key for every changed field between old and new.
pub const ChangeIterator = struct {
    old: *const Config,
    new: *const Config,
    i: usize = 0,

    pub fn next(self: *ChangeIterator) ?Key {
        const fields = comptime @typeInfo(Config).@"struct".field_names;
        while (self.i < fields.len) {
            switch (self.i) {
                inline 0...(fields.len - 1) => |i| {
                    const field = fields[i];
                    self.i += 1;
                    if (!@hasField(Key, field)) continue;
                    const key = @field(Key, field);
                    if (self.old.changed(self.new, key)) return key;
                },

                else => unreachable,
            }
        }

        return null;
    }
};

/// This runs a heuristic to determine if we are likely running
/// Ghostty in a CLI environment. We need this to change some behaviors.
/// We should keep the set of behaviors that depend on this as small
/// as possible because magic sucks, but each place is well documented.
fn probableCliEnvironment() bool {
    // The Windows-only fork treats launches as desktop by default and uses
    // explicit runtime decisions for shell/working-directory behavior.
    if (builtin.os.tag == .windows) return false;

    // If we have TERM_PROGRAM set to a non-empty value, we assume a graphical
    // terminal environment.
    //
    // TODO: This is not available on WASI without libc due to the memory
    // allocation requirement. This restricts this function to said platforms.
    // To be fair, the legacy getenv path had more restrictive issues (no WASI
    // period, or Windows for that matter).
    if (global.environ().containsUnemptyConstant("TERM_PROGRAM")) return true;

    // CLI arguments makes things probable
    if (global.args().vector.len > 1) return true;

    // Unlikely CLI environment
    return false;
}

/// This is used to "replay" the configuration. See loadTheme for details.
const Replay = struct {
    const Step = union(enum) {
        /// An argument to parse as if it came from the CLI or file.
        arg: struct {
            value: [:0]const u8,
            location: cli.Location = .none,
            /// Only for the original inputs. A theme's own arguments become
            /// conditional_arg and the selected theme is read afresh.
            editor: union(enum) {
                none,
                accepted: *const EditorCommand,
                refused,
            } = .none,
        },

        /// A base path to expand relative paths against.
        expand: []const u8,

        /// A conditional argument. This arg is parsed only if all
        /// conditions match (an "AND"). An "OR" can be achieved by
        /// having multiple conditional arg entries.
        conditional_arg: struct {
            conditions: []const Conditional,
            arg: []const u8,
            location: cli.Location = .none,
        },

        /// A diagnostic to be added to the new configuration when
        /// replayed. This should only be used for diagnostics that won't
        /// be reproduced during playback. For example, `config-file`
        /// errors are not reloaded so they should be added here.
        ///
        /// Diagnostics cannot be conditional. They are always present
        /// even if the conditionals don't match. This helps users find
        /// errors in their configuration.
        diagnostic: cli.Diagnostic,

        /// The start of a "-e" argument. This marks the end of
        /// traditional configuration and the beginning of the
        /// "-e" initial command magic. This is separate from "arg"
        /// because there are some behaviors unique to this (i.e.
        /// we want to keep this at the end for config-file).
        ///
        /// Note: when "-e" is used, ONLY this is present and
        /// not an additional "arg" with "-e" value.
        @"-e": cli.Location,

        /// The argument text of an `arg` or `conditional_arg` step, or null
        /// for any other step.
        fn argText(self: Step) ?[]const u8 {
            return switch (self) {
                .arg => |v| v.value,
                .conditional_arg => |v| v.arg,
                else => null,
            };
        }

        fn clone(
            self: Step,
            alloc: Allocator,
        ) Allocator.Error!Step {
            return switch (self) {
                .@"-e" => |v| .{ .@"-e" = try v.clone(alloc) },
                .diagnostic => |v| .{ .diagnostic = try v.clone(alloc) },
                .arg => |v| .{ .arg = .{
                    .value = try alloc.dupeSentinel(u8, v.value, 0),
                    .location = try v.location.clone(alloc),
                    .editor = switch (v.editor) {
                        .accepted => |editor| saved: {
                            const copy = try alloc.create(EditorCommand);
                            copy.* = try editor.clone(alloc);
                            break :saved .{ .accepted = copy };
                        },
                        else => v.editor,
                    },
                } },
                .expand => |v| .{ .expand = try alloc.dupe(u8, v) },
                .conditional_arg => |v| conditional: {
                    var conds = try alloc.alloc(Conditional, v.conditions.len);
                    for (v.conditions, 0..) |cond, i| conds[i] = try cond.clone(alloc);
                    break :conditional .{ .conditional_arg = .{
                        .conditions = conds,
                        .arg = try alloc.dupe(u8, v.arg),
                        .location = try v.location.clone(alloc),
                    } };
                },
            };
        }
    };

    const Iterator = struct {
        const Self = @This();

        config: *Config,
        slice: []const Replay.Step,
        idx: usize = 0,
        current_location: cli.Location = .none,
        /// Skip the steps conditional on the theme. Only `loadTheme` makes
        /// those, from the theme file's lines, so they are a theme read by
        /// an earlier `loadTheme`; set when the theme has just been read.
        skip_theme_lines: bool = false,
        /// A step the replay could not copy for want of memory. Stop and fail
        /// `loadReplay` rather than lose an editor or a recorded problem that
        /// Settings' save checks read (CONFIG-REPLAY-DIAG-FAIL-CLOSED).
        failed: ?Allocator.Error = null,

        pub fn location(self: *const Self, alloc: Allocator) Allocator.Error!?cli.Location {
            // The replay source may be freed as soon as this load completes.
            return try self.current_location.clone(alloc);
        }

        /// End the replay here, recording why (`failed`).
        fn stop(self: *Self, err: Allocator.Error) ?[]const u8 {
            log.warn("replay stopped: a recorded step could not be copied err={}", .{err});
            self.failed = err;
            self.idx = self.slice.len;
            return null;
        }

        pub fn next(self: *Self) ?[]const u8 {
            while (true) {
                if (self.idx >= self.slice.len) return null;
                defer self.idx += 1;
                switch (self.slice[self.idx]) {
                    .expand => |base| self.config.expandPaths(base) catch |err| {
                        // This shouldn't happen because to reach this step
                        // means that it succeeded before. Its possible since
                        // expanding paths is a side effect process that the
                        // world state changed and we can't expand anymore.
                        // In that really unfortunate case, we log a warning.
                        log.warn("error expanding paths err={}", .{err});
                    },

                    .diagnostic => |diag| {
                        // Copied whole, or the replay stops (`failed`).
                        const arena_alloc = self.config._arena.?.allocator();
                        const cloned = diag.clone(arena_alloc) catch |err| return self.stop(err);
                        self.config._diagnostics.append(arena_alloc, cloned) catch |err| return self.stop(err);
                        // Keep it as a step too, as `.expand` does: a config
                        // rebuilt by replay (the one `loadTheme` swaps in)
                        // is replayed again by `changeConditionalState`.
                        self.config._replay_steps.append(arena_alloc, .{ .diagnostic = cloned }) catch |err| return self.stop(err);
                    },

                    .conditional_arg => |v| conditional: {
                        // All conditions must match.
                        for (v.conditions) |cond| {
                            if (self.skip_theme_lines and cond.key == .theme) break :conditional;
                            if (!self.config._conditional_state.match(cond)) {
                                break :conditional;
                            }
                        }

                        self.current_location = v.location;
                        return v.arg;
                    },

                    .arg => |arg| {
                        // Apply the original decision in order, over the new
                        // theme. A refused line sets nothing and its recorded
                        // diagnostic follows. Keep the step for the next switch.
                        if (arg.editor != .none) {
                            const alloc = self.config._arena.?.allocator();
                            const step = self.slice[self.idx].clone(alloc) catch |err| return self.stop(err);
                            self.config._replay_steps.append(alloc, step) catch |err| return self.stop(err);
                            if (step.arg.editor == .accepted) self.config.@"editor-command" = step.arg.editor.accepted.*;
                            continue;
                        }
                        self.current_location = arg.location;
                        return arg.value;
                    },
                    .@"-e" => |place| {
                        self.current_location = place;
                        return "-e";
                    },
                }
            }
        }
    };

    /// Construct a Replay iterator from a slice of replay elements.
    /// This can be used with args.parse and handles intermediate
    /// steps such as expanding relative paths.
    fn iterator(slice: []const Replay.Step, dst: *Config) Iterator {
        return .{ .slice = slice, .config = dst };
    }
};

test "conditional replay clones locations and handles allocation failures" {
    try std.testing.checkAllAllocationFailures(std.testing.allocator, struct {
        fn run(alloc: Allocator) !void {
            const testing = std.testing;
            var arena = ArenaAllocator.init(alloc);
            defer arena.deinit();
            var path = "owned-config.ghostty".*;
            const place: cli.Location = .{ .file = .{ .path = &path, .line = 7 } };
            const steps: []const Replay.Step = &.{
                .{ .arg = .{ .value = "--font-szie=14", .location = place } },
                .{ .conditional_arg = .{
                    .arg = "--skipped=true",
                    .location = .{ .cli = 99 },
                    .conditions = &.{.{ .key = .theme, .op = .eq, .value = "dark" }},
                } },
                .{ .conditional_arg = .{
                    .arg = "--font-size=invalid",
                    .location = place,
                    .conditions = &.{.{ .key = .theme, .op = .eq, .value = "light" }},
                } },
                .{ .arg = .{ .value = "--unknown-cli", .location = .{ .cli = 3 } } },
                .{ .arg = .{ .value = "--unknown-source" } },
                .{ .@"-e" = place },
            };
            const cloned = try arena.allocator().alloc(Replay.Step, steps.len);
            for (steps, cloned) |step, *dst| dst.* = try step.clone(arena.allocator());
            @memset(&path, 'x');

            var cfg = try Config.default(alloc);
            defer cfg.deinit();
            var it = Replay.iterator(cloned, &cfg);
            const expected = [_]cli.Location{
                .{ .file = .{ .path = "owned-config.ghostty", .line = 7 } },
                .{ .file = .{ .path = "owned-config.ghostty", .line = 7 } },
                .{ .cli = 3 },
                .none,
                .{ .file = .{ .path = "owned-config.ghostty", .line = 7 } },
            };
            for (expected) |want| {
                try testing.expect(it.next() != null);
                const got = (try it.location(alloc)).?;
                defer if (got == .file) alloc.free(got.file.path);
                try testing.expectEqualDeep(want, got);
                if (got == .file) {
                    try testing.expect(got.file.path.ptr != it.current_location.file.path.ptr);
                }
            }
            try testing.expect(it.next() == null);
        }
    }.run, .{});
}

/// Valid values for confirm-close-surface
/// c_int because it needs to be extern compatible
/// If this is changed, you must also update ghostty.h
pub const ConfirmCloseSurface = enum(c_int) {
    false,
    true,
    always,
};

/// Valid values for custom-shader-animation
/// c_int because it needs to be extern compatible
/// If this is changed, you must also update ghostty.h
pub const CustomShaderAnimation = enum(c_int) {
    false,
    true,
    always,
};

/// See power-saver-rendering.
pub const PowerSaverRendering = enum {
    auto,
    on,
    off,
};

/// Valid values for fullscreen config option
/// c_int because it needs to be extern compatible
/// If this is changed, you must also update ghostty.h
pub const Fullscreen = enum(c_int) {
    false,
    true,
};

pub const WindowPaddingColor = enum {
    background,
    extend,
    @"extend-always",
};

pub const WindowSubtitle = enum {
    false,
    @"working-directory",
};

pub const LinkPreviews = enum {
    false,
    true,
    osc8,
};

/// See working-directory
pub const WorkingDirectory = union(enum) {
    const Self = @This();

    /// Resolve to the current user's home directory during config finalize.
    home,

    /// Inherit the working directory from the launching process.
    inherit,

    /// Use an explicit working directory path. This may be not be
    /// expanded until finalize is called.
    path: []const u8,

    pub fn parseCLI(self: *Self, alloc: Allocator, input_: ?[]const u8) !void {
        var input = input_ orelse return error.ValueRequired;
        input = std.mem.trim(u8, input, &std.ascii.whitespace);
        if (input.len == 0) return error.ValueRequired;

        // Match path.zig behavior for quoted values.
        if (input.len >= 2 and input[0] == '"' and input[input.len - 1] == '"') {
            input = input[1 .. input.len - 1];
        }

        if (std.mem.eql(u8, input, "home")) {
            self.* = .home;
            return;
        }

        if (std.mem.eql(u8, input, "inherit")) {
            self.* = .inherit;
            return;
        }

        self.* = .{ .path = try alloc.dupe(u8, input) };
    }

    /// Expand tilde paths in .path values.
    pub fn finalize(self: *Self, alloc: Allocator) Allocator.Error!void {
        const path = switch (self.*) {
            .path => |path| path,
            else => return,
        };

        if (!std.mem.startsWith(u8, path, "~/")) return;

        var environ_map = global.environMap() catch |err| {
            log.warn(
                "error expanding home directory for working-directory path={f}: {}",
                .{ internal_os.redact.bytes(path), err },
            );
            return;
        };
        defer environ_map.deinit();

        var buf: [std.fs.max_path_bytes]u8 = undefined;
        const expanded = internal_os.expandHome(global.io(), &environ_map, path, &buf) catch |err| {
            log.warn(
                "error expanding home directory for working-directory path={f}: {}",
                .{ internal_os.redact.bytes(path), err },
            );
            return;
        };

        if (std.mem.eql(u8, expanded, path)) return;
        self.* = .{ .path = try alloc.dupe(u8, expanded) };
    }

    pub fn value(self: Self) ?[]const u8 {
        return switch (self) {
            .path => |path| path,
            .home, .inherit => null,
        };
    }

    pub fn clone(self: Self, alloc: Allocator) Allocator.Error!Self {
        return switch (self) {
            .path => |path| .{ .path = try alloc.dupe(u8, path) },
            else => self,
        };
    }

    pub fn formatEntry(self: Self, formatter: formatterpkg.EntryFormatter) !void {
        switch (self) {
            .home, .inherit => try formatter.formatEntry([]const u8, @tagName(self)),
            .path => |path| try formatter.formatEntry([]const u8, path),
        }
    }

    test "WorkingDirectory parseCLI" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var wd: Self = .inherit;

        try wd.parseCLI(alloc, "inherit");
        try testing.expectEqual(.inherit, wd);

        try wd.parseCLI(alloc, "home");
        try testing.expectEqual(.home, wd);

        try wd.parseCLI(alloc, "~/projects/ghostty");
        try testing.expectEqualStrings("~/projects/ghostty", wd.path);

        try wd.parseCLI(alloc, "\"/tmp path\"");
        try testing.expectEqualStrings("/tmp path", wd.path);
    }

    test "WorkingDirectory finalize" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        var environ_map = try testing.environ.createMap(testing.allocator);
        defer environ_map.deinit();

        {
            var wd: Self = .{ .path = "~/projects/ghostty" };
            try wd.finalize(alloc);

            var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const expected = internal_os.expandHome(
                testing.io,
                &environ_map,
                "~/projects/ghostty",
                &buf,
            ) catch "~/projects/ghostty";
            try testing.expectEqualStrings(expected, wd.value().?);
        }
    }
};

/// Color represents a color using RGB.
///
/// This is a packed struct so that the C API to read color values just
/// works by setting it to a C integer.
pub const Color = struct {
    r: u8,
    g: u8,
    b: u8,

    /// ghostty_config_color_s
    pub const C = extern struct {
        r: u8,
        g: u8,
        b: u8,
    };

    pub fn cval(self: Color) Color.C {
        return .{ .r = self.r, .g = self.g, .b = self.b };
    }

    /// Convert this to the terminal RGB struct
    pub fn toTerminalRGB(self: Color) terminal.color.RGB {
        return .{ .r = self.r, .g = self.g, .b = self.b };
    }

    pub fn parseCLI(input_: ?[]const u8) !Color {
        const input = input_ orelse return error.ValueRequired;
        const rgb: terminal.color.RGB = terminal.color.RGB.parse(input) catch return error.InvalidValue;
        return .{ .r = rgb.r, .g = rgb.g, .b = rgb.b };
    }

    /// Deep copy of the struct. Required by Config.
    pub fn clone(self: Color, _: Allocator) error{}!Color {
        return self;
    }

    /// Compare if two of our value are requal. Required by Config.
    pub fn equal(self: Color, other: Color) bool {
        return std.meta.eql(self, other);
    }

    /// Used by Formatter
    pub fn formatEntry(self: Color, formatter: formatterpkg.EntryFormatter) !void {
        var buf: [128]u8 = undefined;
        try formatter.formatEntry(
            []const u8,
            try self.formatBuf(&buf),
        );
    }

    /// Format the color as a string.
    pub fn formatBuf(self: Color, buf: []u8) Allocator.Error![]const u8 {
        return std.mem.print(
            buf,
            "#{x:0>2}{x:0>2}{x:0>2}",
            .{ self.r, self.g, self.b },
        ) catch error.OutOfMemory;
    }

    test "parseCLI hex" {
        const testing = std.testing;

        try testing.expectEqual(Color{ .r = 0, .g = 0, .b = 0 }, try Color.parseCLI("#000000"));
        try testing.expectEqual(Color{ .r = 10, .g = 11, .b = 12 }, try Color.parseCLI("#0A0B0C"));
        try testing.expectEqual(Color{ .r = 10, .g = 11, .b = 12 }, try Color.parseCLI("0A0B0C"));
        try testing.expectEqual(Color{ .r = 255, .g = 255, .b = 255 }, try Color.parseCLI("FFFFFF"));
        try testing.expectEqual(Color{ .r = 255, .g = 255, .b = 255 }, try Color.parseCLI("FFF"));
        try testing.expectEqual(Color{ .r = 51, .g = 68, .b = 85 }, try Color.parseCLI("#345"));
    }

    test "parseCLI from name" {
        try std.testing.expectEqual(Color{ .r = 0, .g = 0, .b = 0 }, try Color.parseCLI("black"));
    }

    test "formatConfig" {
        const testing = std.testing;
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();

        var color: Color = .{ .r = 10, .g = 11, .b = 12 };
        try color.formatEntry(formatterpkg.entryFormatter("a", &buf.writer));
        try std.testing.expectEqualSlices(u8, "a = #0a0b0c\n", buf.written());
    }

    test "parseCLI with whitespace" {
        const testing = std.testing;
        try testing.expectEqual(
            Color{ .r = 0xAA, .g = 0xBB, .b = 0xCC },
            try Color.parseCLI(" #AABBCC   "),
        );
        try testing.expectEqual(
            Color{ .r = 0, .g = 0, .b = 0 },
            try Color.parseCLI("  black "),
        );
    }
};

/// Represents color values that can also reference special color
/// values such as "cell-foreground" or "cell-background".
pub const TerminalColor = union(enum) {
    color: Color,
    @"cell-foreground",
    @"cell-background",

    pub fn parseCLI(input_: ?[]const u8) !TerminalColor {
        const input = input_ orelse return error.ValueRequired;
        if (std.mem.eql(u8, input, "cell-foreground")) return .@"cell-foreground";
        if (std.mem.eql(u8, input, "cell-background")) return .@"cell-background";
        return .{ .color = try Color.parseCLI(input) };
    }

    pub fn toTerminalRGB(self: TerminalColor) ?terminal.color.RGB {
        return switch (self) {
            .color => |v| v.toTerminalRGB(),
            .@"cell-foreground", .@"cell-background" => null,
        };
    }

    /// Used by Formatter
    pub fn formatEntry(self: TerminalColor, formatter: formatterpkg.EntryFormatter) !void {
        switch (self) {
            .color => try self.color.formatEntry(formatter),

            .@"cell-foreground",
            .@"cell-background",
            => try formatter.formatEntry([:0]const u8, @tagName(self)),
        }
    }

    test "parseCLI" {
        const testing = std.testing;

        try testing.expectEqual(
            TerminalColor{ .color = Color{ .r = 78, .g = 42, .b = 132 } },
            try TerminalColor.parseCLI("#4e2a84"),
        );
        try testing.expectEqual(
            TerminalColor{ .color = Color{ .r = 0, .g = 0, .b = 0 } },
            try TerminalColor.parseCLI("black"),
        );
        try testing.expectEqual(
            TerminalColor.@"cell-foreground",
            try TerminalColor.parseCLI("cell-foreground"),
        );
        try testing.expectEqual(
            TerminalColor.@"cell-background",
            try TerminalColor.parseCLI("cell-background"),
        );

        try testing.expectError(error.InvalidValue, TerminalColor.parseCLI("a"));
    }

    test "formatConfig" {
        const testing = std.testing;
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();

        var sc: TerminalColor = .@"cell-foreground";
        try sc.formatEntry(formatterpkg.entryFormatter("a", &buf.writer));
        try testing.expectEqualSlices(u8, "a = cell-foreground\n", buf.written());
    }
};

/// Represents color values that can be used for bold. See `bold-color`.
pub const BoldColor = union(enum) {
    color: Color,
    bright,

    /// Convert to the terminal-native BoldColor type.
    pub fn toTerminal(self: BoldColor) terminal.style.Style.BoldColor {
        return switch (self) {
            .color => |col| .{ .color = col.toTerminalRGB() },
            .bright => .bright,
        };
    }

    pub fn parseCLI(input_: ?[]const u8) !BoldColor {
        const input = input_ orelse return error.ValueRequired;
        if (std.mem.eql(u8, input, "bright")) return .bright;
        return .{ .color = try Color.parseCLI(input) };
    }

    /// Used by Formatter
    pub fn formatEntry(self: BoldColor, formatter: formatterpkg.EntryFormatter) !void {
        switch (self) {
            .color => try self.color.formatEntry(formatter),
            .bright => try formatter.formatEntry(
                [:0]const u8,
                @tagName(self),
            ),
        }
    }

    test "parseCLI" {
        const testing = std.testing;

        try testing.expectEqual(
            BoldColor{ .color = Color{ .r = 78, .g = 42, .b = 132 } },
            try BoldColor.parseCLI("#4e2a84"),
        );
        try testing.expectEqual(
            BoldColor{ .color = Color{ .r = 0, .g = 0, .b = 0 } },
            try BoldColor.parseCLI("black"),
        );
        try testing.expectEqual(
            BoldColor.bright,
            try BoldColor.parseCLI("bright"),
        );

        try testing.expectError(error.InvalidValue, BoldColor.parseCLI("a"));
    }

    test "formatConfig" {
        const testing = std.testing;
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();

        var sc: BoldColor = .bright;
        try sc.formatEntry(formatterpkg.entryFormatter("a", &buf.writer));
        try testing.expectEqualSlices(u8, "a = bright\n", buf.written());
    }
};

pub const ColorList = struct {
    const Self = @This();

    colors: std.ArrayList(Color) = .empty,
    colors_c: std.ArrayList(Color.C) = .empty,

    /// ghostty_config_color_list_s
    pub const C = extern struct {
        colors: [*]Color.C,
        len: usize,
    };

    pub fn cval(self: *const Self) C {
        return .{
            .colors = self.colors_c.items.ptr,
            .len = self.colors_c.items.len,
        };
    }

    pub fn parseCLI(
        self: *Self,
        alloc: Allocator,
        input_: ?[]const u8,
    ) !void {
        const input = input_ orelse return error.ValueRequired;
        if (input.len == 0) return error.ValueRequired;

        // Always reset on parse
        self.* = .{};

        // Split the input by commas and parse each color
        var it = std.mem.tokenizeScalar(u8, input, ',');
        var count: usize = 0;
        while (it.next()) |raw| {
            count += 1;
            if (count > 64) return error.InvalidValue;

            // Trim whitespace from each color value
            const trimmed = std.mem.trim(u8, raw, " \t");
            const color = try Color.parseCLI(trimmed);
            try self.colors.append(alloc, color);
            try self.colors_c.append(alloc, color.cval());
        }

        // If no colors were parsed, we need to return an error
        if (self.colors.items.len == 0) return error.InvalidValue;

        assert(self.colors.items.len == self.colors_c.items.len);
    }

    pub fn clone(
        self: *const Self,
        alloc: Allocator,
    ) Allocator.Error!Self {
        return .{
            .colors = try self.colors.clone(alloc),
            .colors_c = try self.colors_c.clone(alloc),
        };
    }

    /// Compare if two of our value are requal. Required by Config.
    pub fn equal(self: Self, other: Self) bool {
        const itemsA = self.colors.items;
        const itemsB = other.colors.items;
        if (itemsA.len != itemsB.len) return false;
        for (itemsA, itemsB) |a, b| {
            if (!a.equal(b)) return false;
        } else return true;
    }

    /// Used by Formatter
    pub fn formatEntry(
        self: Self,
        formatter: anytype,
    ) !void {
        // If no items, we want to render an empty field.
        if (self.colors.items.len == 0) {
            try formatter.formatEntry(void, {});
            return;
        }

        // Build up the value of our config. Our buffer size should be
        // sized to contain all possible maximum values.
        var buf: [1024]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        for (self.colors.items, 0..) |color, i| {
            var color_buf: [128]u8 = undefined;
            const color_str = try color.formatBuf(&color_buf);
            if (i != 0) writer.writeByte(',') catch return error.OutOfMemory;
            writer.writeAll(color_str) catch return error.OutOfMemory;
        }

        try formatter.formatEntry(
            []const u8,
            writer.buffered(),
        );
    }

    test "parseCLI" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var p: Self = .{};
        try p.parseCLI(alloc, "black,white");
        try testing.expectEqual(2, p.colors.items.len);

        // Test whitespace handling
        try p.parseCLI(alloc, "black, white"); // space after comma
        try testing.expectEqual(2, p.colors.items.len);
        try p.parseCLI(alloc, "black , white"); // spaces around comma
        try testing.expectEqual(2, p.colors.items.len);
        try p.parseCLI(alloc, " black , white "); // extra spaces at ends
        try testing.expectEqual(2, p.colors.items.len);

        // Error cases
        try testing.expectError(error.ValueRequired, p.parseCLI(alloc, null));
        try testing.expectError(error.InvalidValue, p.parseCLI(alloc, " "));
    }

    test "format" {
        const testing = std.testing;
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();

        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var p: Self = .{};
        try p.parseCLI(alloc, "black,white");
        try p.formatEntry(formatterpkg.entryFormatter("a", &buf.writer));
        try std.testing.expectEqualSlices(u8, "a = #000000,#ffffff\n", buf.written());
    }

    test "clone" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var source: Self = .{};
        try source.parseCLI(alloc, "#ff0000,#00ff00,#0000ff");

        const cloned = try source.clone(alloc);

        try testing.expect(source.equal(cloned));
        try testing.expectEqual(source.colors_c.items.len, cloned.colors_c.items.len);
        for (source.colors_c.items, cloned.colors_c.items) |src_c, clone_c| {
            try testing.expectEqual(src_c.r, clone_c.r);
            try testing.expectEqual(src_c.g, clone_c.g);
            try testing.expectEqual(src_c.b, clone_c.b);
        }
    }
};

/// Palette is the 256 color palette for 256-color mode.
pub const Palette = struct {
    const Self = @This();

    /// The actual value that is updated as we parse.
    value: terminal.color.Palette = terminal.color.default,

    /// Keep track of which indexes were manually set by the user.
    mask: terminal.color.PaletteMask = .empty,

    /// ghostty_config_palette_s
    pub const C = extern struct {
        colors: [256]Color.C,
    };

    pub fn cval(self: Self) Palette.C {
        var result: Palette.C = undefined;
        for (self.value, 0..) |color, i| {
            result.colors[i] = Color.C{
                .r = color.r,
                .g = color.g,
                .b = color.b,
            };
        }

        return result;
    }

    pub fn parseCLI(
        self: *Self,
        input: ?[]const u8,
    ) !void {
        const value = input orelse return error.ValueRequired;
        const entry = terminal.color.parsePaletteEntry(value) catch |err| switch (err) {
            error.Overflow => return error.Overflow,
            error.InvalidFormat => return error.InvalidValue,
        };
        self.value[entry.index] = entry.color;
        self.mask.set(entry.index);
    }

    /// Deep copy of the struct. Required by Config.
    pub fn clone(self: Self, _: Allocator) error{}!Self {
        return self;
    }

    /// Compare if two of our value are requal. Required by Config.
    pub fn equal(self: Self, other: Self) bool {
        return std.meta.eql(self, other);
    }

    /// Used by Formatter
    pub fn formatEntry(self: Self, formatter: formatterpkg.EntryFormatter) !void {
        var buf: [128]u8 = undefined;
        for (0.., self.value) |k, v| {
            try formatter.formatEntry(
                []const u8,
                std.mem.print(
                    &buf,
                    "{d}=#{x:0>2}{x:0>2}{x:0>2}",
                    .{ k, v.r, v.g, v.b },
                ) catch return error.OutOfMemory,
            );
        }
    }

    test "parseCLI" {
        const testing = std.testing;

        var p: Self = .{};
        try p.parseCLI("0=#AABBCC");
        try testing.expect(p.value[0].r == 0xAA);
        try testing.expect(p.value[0].g == 0xBB);
        try testing.expect(p.value[0].b == 0xCC);
        try testing.expect(p.mask.isSet(0));
        try testing.expect(!p.mask.isSet(1));
    }

    test "parseCLI base" {
        const testing = std.testing;

        var p: Self = .{};

        try p.parseCLI("0b1=#014589");
        try p.parseCLI("0o7=#234567");
        try p.parseCLI("0xF=#ABCDEF");

        try testing.expect(p.value[0b1].r == 0x01);
        try testing.expect(p.value[0b1].g == 0x45);
        try testing.expect(p.value[0b1].b == 0x89);

        try testing.expect(p.value[0o7].r == 0x23);
        try testing.expect(p.value[0o7].g == 0x45);
        try testing.expect(p.value[0o7].b == 0x67);

        try testing.expect(p.value[0xF].r == 0xAB);
        try testing.expect(p.value[0xF].g == 0xCD);
        try testing.expect(p.value[0xF].b == 0xEF);

        try testing.expect(p.mask.isSet(0b1));
        try testing.expect(p.mask.isSet(0o7));
        try testing.expect(p.mask.isSet(0xF));
        try testing.expect(!p.mask.isSet(0));
        try testing.expect(!p.mask.isSet(2));
    }

    test "parseCLI overflow" {
        const testing = std.testing;

        var p: Self = .{};
        try testing.expectError(error.Overflow, p.parseCLI("256=#AABBCC"));
        // Mask should remain empty since parsing failed.
        try testing.expectEqual(@as(usize, 0), p.mask.count());
    }

    test "formatConfig" {
        const testing = std.testing;
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();

        var list: Self = .{};
        try list.formatEntry(formatterpkg.entryFormatter("a", &buf.writer));
        try std.testing.expectEqualSlices(u8, "a = 0=#1d1f21\n", buf.written()[0..14]);
    }

    test "parseCLI with whitespace" {
        const testing = std.testing;

        var p: Self = .{};
        try p.parseCLI("0 =  #AABBCC");
        try p.parseCLI(" 1= #DDEEFF    ");
        try p.parseCLI("  2  =  #123456 ");

        try testing.expect(p.value[0].r == 0xAA);
        try testing.expect(p.value[0].g == 0xBB);
        try testing.expect(p.value[0].b == 0xCC);

        try testing.expect(p.value[1].r == 0xDD);
        try testing.expect(p.value[1].g == 0xEE);
        try testing.expect(p.value[1].b == 0xFF);

        try testing.expect(p.value[2].r == 0x12);
        try testing.expect(p.value[2].g == 0x34);
        try testing.expect(p.value[2].b == 0x56);

        try testing.expect(p.mask.isSet(0));
        try testing.expect(p.mask.isSet(1));
        try testing.expect(p.mask.isSet(2));
        try testing.expect(!p.mask.isSet(3));
    }
};

/// RepeatableString is a string value that can be repeated to accumulate
/// a list of strings. This isn't called "StringList" because I find that
/// sometimes leads to confusion that it _accepts_ a list such as
/// comma-separated values.
pub const RepeatableString = struct {
    const Self = @This();

    // Allocator for the list is the arena for the parent config.
    list: std.ArrayList([:0]const u8) = .empty,

    // If true, then the next value will clear the list and start over
    // rather than append. This is a bit of a hack but is here to make
    // the font-family set of configurations work with CLI parsing.
    overwrite_next: bool = false,

    pub fn parseCLI(self: *Self, alloc: Allocator, input: ?[]const u8) !void {
        const value = input orelse return error.ValueRequired;

        // Empty value resets the list
        if (value.len == 0) {
            self.list.clearRetainingCapacity();
            return;
        }

        // If we're overwriting then we clear before appending
        if (self.overwrite_next) {
            self.list.clearRetainingCapacity();
            self.overwrite_next = false;
        }

        const copy = try alloc.dupeSentinel(u8, value, 0);
        try self.list.append(alloc, copy);
    }

    /// Deep copy of the struct. Required by Config.
    pub fn clone(self: *const Self, alloc: Allocator) Allocator.Error!Self {
        // Copy the list and all the strings in the list.
        var list = try std.ArrayListUnmanaged([:0]const u8).initCapacity(
            alloc,
            self.list.items.len,
        );
        errdefer {
            for (list.items) |item| alloc.free(item);
            list.deinit(alloc);
        }
        for (self.list.items) |item| {
            const copy = try alloc.dupeSentinel(u8, item, 0);
            list.appendAssumeCapacity(copy);
        }

        return .{ .list = list };
    }

    /// The number of items in the list
    pub fn count(self: Self) usize {
        return self.list.items.len;
    }

    /// Compare if two of our value are requal. Required by Config.
    pub fn equal(self: Self, other: Self) bool {
        const itemsA = self.list.items;
        const itemsB = other.list.items;
        if (itemsA.len != itemsB.len) return false;
        for (itemsA, itemsB) |a, b| {
            if (!std.mem.eql(u8, a, b)) return false;
        } else return true;
    }

    /// Used by Formatter
    pub fn formatEntry(self: Self, formatter: formatterpkg.EntryFormatter) !void {
        // If no items, we want to render an empty field.
        if (self.list.items.len == 0) {
            try formatter.formatEntry(void, {});
            return;
        }

        for (self.list.items) |value| {
            try formatter.formatEntry([]const u8, value);
        }
    }

    test "parseCLI" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var list: Self = .{};
        try list.parseCLI(alloc, "A");
        try list.parseCLI(alloc, "B");
        try testing.expectEqual(@as(usize, 2), list.list.items.len);

        try list.parseCLI(alloc, "");
        try testing.expectEqual(@as(usize, 0), list.list.items.len);
    }

    test "parseCLI overwrite" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var list: Self = .{};
        try list.parseCLI(alloc, "A");

        // Set our overwrite flag
        list.overwrite_next = true;

        try list.parseCLI(alloc, "B");
        try testing.expectEqual(@as(usize, 1), list.list.items.len);
        try list.parseCLI(alloc, "C");
        try testing.expectEqual(@as(usize, 2), list.list.items.len);
    }

    test "formatConfig empty" {
        const testing = std.testing;
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();

        var list: Self = .{};
        try list.formatEntry(formatterpkg.entryFormatter("a", &buf.writer));
        try std.testing.expectEqualSlices(u8, "a = \n", buf.written());
    }

    test "formatConfig single item" {
        const testing = std.testing;
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();

        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var list: Self = .{};
        try list.parseCLI(alloc, "A");
        try list.formatEntry(formatterpkg.entryFormatter("a", &buf.writer));
        try std.testing.expectEqualSlices(u8, "a = A\n", buf.written());
    }

    test "formatConfig multiple items" {
        const testing = std.testing;
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();

        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var list: Self = .{};
        try list.parseCLI(alloc, "A");
        try list.parseCLI(alloc, "B");
        try list.formatEntry(formatterpkg.entryFormatter("a", &buf.writer));
        try std.testing.expectEqualSlices(u8, "a = A\na = B\n", buf.written());
    }
};

/// SelectionWordChars stores the parsed codepoints for word boundary
/// characters used during text selection. The string is parsed once
/// during configuration and stored as u21 codepoints for efficient
/// lookup during selection operations.
pub const SelectionWordChars = struct {
    const Self = @This();

    /// The parsed codepoints. Always includes null (U+0000) at index 0.
    codepoints: []const u21 = &terminal.selection_codepoints.default_word_boundaries,

    pub fn parseCLI(self: *Self, alloc: Allocator, input: ?[]const u8) !void {
        const value = input orelse return error.ValueRequired;

        // Parse string with Zig escape sequence support into codepoints
        var list: std.ArrayList(u21) = .empty;
        defer list.deinit(alloc);

        // Always include null as first boundary
        try list.append(alloc, 0);

        var it = string.codepointIterator(value);
        while (it.next() catch return error.InvalidValue) |codepoint| {
            try list.append(alloc, codepoint);
        }

        self.codepoints = try list.toOwnedSlice(alloc);
    }

    /// Deep copy of the struct. Required by Config.
    pub fn clone(self: *const Self, alloc: Allocator) Allocator.Error!Self {
        const copy = try alloc.dupe(u21, self.codepoints);
        return .{ .codepoints = copy };
    }

    /// Compare if two values are equal. Required by Config.
    pub fn equal(self: Self, other: Self) bool {
        return std.mem.eql(u21, self.codepoints, other.codepoints);
    }

    /// Used by Formatter
    pub fn formatEntry(self: Self, formatter: formatterpkg.EntryFormatter) !void {
        // Convert codepoints back to UTF-8 string for display
        var buf: [4096]u8 = undefined;
        var pos: usize = 0;

        // Skip the null character at index 0
        for (self.codepoints[1..]) |codepoint| {
            var utf8_buf: [4]u8 = undefined;
            const len = std.unicode.utf8Encode(codepoint, &utf8_buf) catch continue;
            if (pos + len > buf.len) break;
            @memcpy(buf[pos..][0..len], utf8_buf[0..len]);
            pos += len;
        }

        try formatter.formatEntry([]const u8, buf[0..pos]);
    }

    test "parseCLI" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var chars: Self = .{};
        try chars.parseCLI(alloc, " \t;,");

        // Should have null + 4 characters
        try testing.expectEqual(@as(usize, 5), chars.codepoints.len);
        try testing.expectEqual(@as(u21, 0), chars.codepoints[0]);
        try testing.expectEqual(@as(u21, ' '), chars.codepoints[1]);
        try testing.expectEqual(@as(u21, '\t'), chars.codepoints[2]);
        try testing.expectEqual(@as(u21, ';'), chars.codepoints[3]);
        try testing.expectEqual(@as(u21, ','), chars.codepoints[4]);
    }

    test "parseCLI escape sequences" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        // \t escape should be parsed as tab
        var chars: Self = .{};
        try chars.parseCLI(alloc, " \\t;,");

        try testing.expectEqual(@as(usize, 5), chars.codepoints.len);
        try testing.expectEqual(@as(u21, 0), chars.codepoints[0]);
        try testing.expectEqual(@as(u21, ' '), chars.codepoints[1]);
        try testing.expectEqual(@as(u21, '\t'), chars.codepoints[2]);
        try testing.expectEqual(@as(u21, ';'), chars.codepoints[3]);
        try testing.expectEqual(@as(u21, ','), chars.codepoints[4]);
    }

    test "parseCLI backslash escape" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        // \\ should be parsed as a single backslash
        var chars: Self = .{};
        try chars.parseCLI(alloc, "\\\\;");

        try testing.expectEqual(@as(usize, 3), chars.codepoints.len);
        try testing.expectEqual(@as(u21, 0), chars.codepoints[0]);
        try testing.expectEqual(@as(u21, '\\'), chars.codepoints[1]);
        try testing.expectEqual(@as(u21, ';'), chars.codepoints[2]);
    }

    test "parseCLI unicode escape" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        // \u{2502} should be parsed as │
        var chars: Self = .{};
        try chars.parseCLI(alloc, "\\u{2502};");

        try testing.expectEqual(@as(usize, 3), chars.codepoints.len);
        try testing.expectEqual(@as(u21, 0), chars.codepoints[0]);
        try testing.expectEqual(@as(u21, '│'), chars.codepoints[1]);
        try testing.expectEqual(@as(u21, ';'), chars.codepoints[2]);
    }

    test "parseCLI truncated UTF-8" {
        const testing = std.testing;
        for ([_][]const u8{
            "\xc2",
            "\xe2",
            "\xe2\x94",
            "\xf0",
            "\xf0\x9f",
            "\xf0\x9f\x98",
        }) |input| {
            var chars: Self = .{};
            try testing.expectError(error.InvalidValue, chars.parseCLI(testing.allocator, input));
        }
    }
};

/// FontVariation is a repeatable configuration value that sets a single
/// font variation value. Font variations are configurations for what
/// are often called "variable fonts." The font files usually end in
/// "-VF.ttf."
///
/// The value for this is in the format of `id=value` where `id` is the
/// 4-character font variation axis identifier and `value` is the
/// floating point value for that axis. For more details on font variations
/// see the MDN font-variation-settings documentation since this copies that
/// behavior almost exactly:
///
/// https://developer.mozilla.org/en-US/docs/Web/CSS/font-variation-settings
pub const RepeatableFontVariation = struct {
    const Self = @This();

    // Allocator for the list is the arena for the parent config.
    list: std.ArrayListUnmanaged(FontVariation) = .empty,

    pub fn parseCLI(self: *Self, alloc: Allocator, input_: ?[]const u8) !void {
        const input = input_ orelse return error.ValueRequired;
        const eql_idx = std.mem.indexOf(u8, input, "=") orelse return error.InvalidValue;
        const whitespace = " \t";
        const key = std.mem.trim(u8, input[0..eql_idx], whitespace);
        const value = std.mem.trim(u8, input[eql_idx + 1 ..], whitespace);
        if (key.len != 4) return error.InvalidValue;
        try self.list.append(alloc, .{
            .id = FontVariation.Id.init(@ptrCast(key.ptr)),
            .value = std.fmt.parseFloat(f64, value) catch return error.InvalidValue,
        });
    }

    /// Deep copy of the struct. Required by Config.
    pub fn clone(self: *const Self, alloc: Allocator) Allocator.Error!Self {
        return .{
            .list = try self.list.clone(alloc),
        };
    }

    /// Compare if two of our value are requal. Required by Config.
    pub fn equal(self: Self, other: Self) bool {
        const itemsA = self.list.items;
        const itemsB = other.list.items;
        if (itemsA.len != itemsB.len) return false;
        for (itemsA, itemsB) |a, b| {
            if (!std.meta.eql(a, b)) return false;
        } else return true;
    }

    /// Used by Formatter
    pub fn formatEntry(
        self: Self,
        formatter: anytype,
    ) !void {
        if (self.list.items.len == 0) {
            try formatter.formatEntry(void, {});
            return;
        }

        var buf: [128]u8 = undefined;
        for (self.list.items) |value| {
            const str = std.mem.print(&buf, "{s}={d}", .{
                value.id.str(),
                value.value,
            }) catch return error.OutOfMemory;
            try formatter.formatEntry([]const u8, str);
        }
    }

    test "parseCLI" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var list: Self = .{};
        try list.parseCLI(alloc, "wght=200");
        try list.parseCLI(alloc, "slnt=-15");

        try testing.expectEqual(@as(usize, 2), list.list.items.len);
        try testing.expectEqual(FontVariation{
            .id = FontVariation.Id.init("wght"),
            .value = 200,
        }, list.list.items[0]);
        try testing.expectEqual(FontVariation{
            .id = FontVariation.Id.init("slnt"),
            .value = -15,
        }, list.list.items[1]);
    }

    test "parseCLI with whitespace" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var list: Self = .{};
        try list.parseCLI(alloc, "wght =200");
        try list.parseCLI(alloc, "slnt= -15");

        try testing.expectEqual(@as(usize, 2), list.list.items.len);
        try testing.expectEqual(FontVariation{
            .id = FontVariation.Id.init("wght"),
            .value = 200,
        }, list.list.items[0]);
        try testing.expectEqual(FontVariation{
            .id = FontVariation.Id.init("slnt"),
            .value = -15,
        }, list.list.items[1]);
    }

    test "formatConfig single" {
        const testing = std.testing;
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();

        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var list: Self = .{};
        try list.parseCLI(alloc, "wght = 200");
        try list.formatEntry(formatterpkg.entryFormatter("a", &buf.writer));
        try std.testing.expectEqualSlices(u8, "a = wght=200\n", buf.written());
    }
};

/// Returns true if the given key event would trigger a keybinding
/// if it were to be processed. This is useful for determining if
/// a key event should be sent to the terminal or not.
pub fn keyEventIsBinding(
    self: *Config,
    event: inputpkg.KeyEvent,
) bool {
    switch (event.action) {
        .release => return false,
        .press, .repeat => {},
    }

    // If we have a keybinding for this event then we return true.
    return self.keybind.set.getEvent(event) != null;
}

/// Stores a set of keybinds.
pub const Keybinds = struct {
    set: inputpkg.Binding.Set = .{},

    /// Defined key tables. The default key table is always the root "set",
    /// which allows all table names to be available without reservation.
    tables: std.StringArrayHashMapUnmanaged(inputpkg.Binding.Set) = .empty,

    /// The most recent binding target for `chain=` additions.
    ///
    /// This is intentionally tracked at the Keybinds level so that chains can
    /// apply across table boundaries according to parse order.
    chain_target: union(enum) {
        root,
        table: []const u8,
    } = .root,

    pub fn init(self: *Keybinds, alloc: Allocator) !void {
        // We don't clear the memory because it's in the arena and unlikely
        // to be free-able anyways (since arenas can only clear the last
        // allocated value). This isn't a memory leak because the arena
        // will be freed when the config is freed.
        self.set = .{};
        self.tables = .empty;
        self.chain_target = .root;

        // keybinds for opening and reloading config
        try self.set.put(
            alloc,
            .{ .key = .{ .unicode = ',' }, .mods = inputpkg.ctrlOrSuper(.{ .shift = true }) },
            .{ .reload_config = {} },
        );
        try self.set.put(
            alloc,
            .{ .key = .{ .unicode = ',' }, .mods = inputpkg.ctrlOrSuper(.{}) },
            .{ .open_config = .default },
        );

        {
            try self.set.put(
                alloc,
                .{ .key = .{ .physical = .copy } },
                .{ .copy_to_clipboard = .mixed },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .physical = .paste } },
                .paste_from_clipboard,
            );

            // On non-MacOS desktop envs (Windows, KDE, Gnome, Xfce), ctrl+insert is an
            // alt keybinding for Copy and shift+ins is an alt keybinding for Paste
            //
            // The order of these blocks is important. The *last* added keybind for a given action is
            // what will display in the menu. We want the more typical keybinds after this block to be
            // the standard
            if (!builtin.target.os.tag.isDarwin()) {
                try self.set.put(
                    alloc,
                    .{ .key = .{ .physical = .insert }, .mods = .{ .ctrl = true } },
                    .{ .copy_to_clipboard = .mixed },
                );
                try self.set.put(
                    alloc,
                    .{ .key = .{ .physical = .insert }, .mods = .{ .shift = true } },
                    .{ .paste_from_clipboard = {} },
                );
            }

            // On macOS we default to super but Linux ctrl+shift since
            // ctrl+c is to kill the process.
            const mods: inputpkg.Mods = if (builtin.target.os.tag.isDarwin())
                .{ .super = true }
            else
                .{ .ctrl = true, .shift = true };

            try self.set.putFlags(
                alloc,
                .{ .key = .{ .unicode = 'c' }, .mods = mods },
                .{ .copy_to_clipboard = .mixed },
                .{ .performable = true },
            );
            try self.set.putFlags(
                alloc,
                .{ .key = .{ .unicode = 'v' }, .mods = mods },
                .paste_from_clipboard,
                .{ .performable = true },
            );
        }

        // Increase font size mapping for keyboards with dedicated plus keys (like german)
        // Note: this order matters below because the C API will only return
        // the last keybinding for a given action. The macOS app uses this to
        // set the expected keybind for the menu.
        try self.set.put(
            alloc,
            .{ .key = .{ .unicode = '=' }, .mods = inputpkg.ctrlOrSuper(.{}) },
            .{ .increase_font_size = 1 },
        );
        try self.set.put(
            alloc,
            .{ .key = .{ .unicode = '+' }, .mods = inputpkg.ctrlOrSuper(.{}) },
            .{ .increase_font_size = 1 },
        );

        try self.set.put(
            alloc,
            .{ .key = .{ .unicode = '-' }, .mods = inputpkg.ctrlOrSuper(.{}) },
            .{ .decrease_font_size = 1 },
        );
        try self.set.put(
            alloc,
            .{ .key = .{ .unicode = '0' }, .mods = inputpkg.ctrlOrSuper(.{}) },
            .{ .reset_font_size = {} },
        );

        try self.set.put(
            alloc,
            .{ .key = .{ .unicode = 'j' }, .mods = .{ .shift = true, .ctrl = true, .super = true } },
            .{ .write_screen_file = .copy },
        );

        try self.set.put(
            alloc,
            .{ .key = .{ .unicode = 'j' }, .mods = inputpkg.ctrlOrSuper(.{ .shift = true }) },
            .{ .write_screen_file = .paste },
        );

        try self.set.put(
            alloc,
            .{ .key = .{ .unicode = 'j' }, .mods = inputpkg.ctrlOrSuper(.{ .shift = true, .alt = true }) },
            .{ .write_screen_file = .open },
        );

        // Expand Selection
        try self.set.putFlags(
            alloc,
            .{ .key = .{ .physical = .arrow_left }, .mods = .{ .shift = true } },
            .{ .adjust_selection = .left },
            .{ .performable = true },
        );
        try self.set.putFlags(
            alloc,
            .{ .key = .{ .physical = .arrow_right }, .mods = .{ .shift = true } },
            .{ .adjust_selection = .right },
            .{ .performable = true },
        );
        try self.set.putFlags(
            alloc,
            .{ .key = .{ .physical = .arrow_up }, .mods = .{ .shift = true } },
            .{ .adjust_selection = .up },
            .{ .performable = true },
        );
        try self.set.putFlags(
            alloc,
            .{ .key = .{ .physical = .arrow_down }, .mods = .{ .shift = true } },
            .{ .adjust_selection = .down },
            .{ .performable = true },
        );
        try self.set.putFlags(
            alloc,
            .{ .key = .{ .physical = .page_up }, .mods = .{ .shift = true } },
            .{ .adjust_selection = .page_up },
            .{ .performable = true },
        );
        try self.set.putFlags(
            alloc,
            .{ .key = .{ .physical = .page_down }, .mods = .{ .shift = true } },
            .{ .adjust_selection = .page_down },
            .{ .performable = true },
        );
        try self.set.putFlags(
            alloc,
            .{ .key = .{ .physical = .home }, .mods = .{ .shift = true } },
            .{ .adjust_selection = .home },
            .{ .performable = true },
        );
        try self.set.putFlags(
            alloc,
            .{ .key = .{ .physical = .end }, .mods = .{ .shift = true } },
            .{ .adjust_selection = .end },
            .{ .performable = true },
        );

        // Tabs common to all platforms
        try self.set.put(
            alloc,
            .{ .key = .{ .physical = .tab }, .mods = .{ .ctrl = true, .shift = true } },
            .{ .previous_tab = {} },
        );
        try self.set.put(
            alloc,
            .{ .key = .{ .physical = .tab }, .mods = .{ .ctrl = true } },
            .{ .next_tab = {} },
        );

        // Windowing
        if (comptime !builtin.target.os.tag.isDarwin()) {
            try self.set.put(
                alloc,
                .{ .key = .{ .unicode = 'n' }, .mods = .{ .ctrl = true, .shift = true } },
                .{ .new_window = {} },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .unicode = 'w' }, .mods = .{ .ctrl = true, .shift = true } },
                .{ .close_surface = {} },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .unicode = 'q' }, .mods = .{ .ctrl = true, .shift = true } },
                .{ .quit = {} },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .physical = .f4 }, .mods = .{ .alt = true } },
                .{ .close_window = {} },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .unicode = 't' }, .mods = .{ .ctrl = true, .shift = true } },
                .{ .new_tab = {} },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .unicode = 'w' }, .mods = .{ .ctrl = true, .shift = true } },
                .{ .close_tab = .this },
            );
            try self.set.putFlags(
                alloc,
                .{ .key = .{ .physical = .arrow_left }, .mods = .{ .ctrl = true, .shift = true } },
                .{ .previous_tab = {} },
                .{ .performable = true },
            );
            try self.set.putFlags(
                alloc,
                .{ .key = .{ .physical = .arrow_right }, .mods = .{ .ctrl = true, .shift = true } },
                .{ .next_tab = {} },
                .{ .performable = true },
            );
            try self.set.putFlags(
                alloc,
                .{ .key = .{ .physical = .page_up }, .mods = .{ .ctrl = true } },
                .{ .previous_tab = {} },
                .{ .performable = true },
            );
            try self.set.putFlags(
                alloc,
                .{ .key = .{ .physical = .page_down }, .mods = .{ .ctrl = true } },
                .{ .next_tab = {} },
                .{ .performable = true },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .unicode = 'o' }, .mods = .{ .ctrl = true, .shift = true } },
                .{ .new_split = .right },
            );
            // Narrator can reserve O for reading commands. Keep a physical-key
            // fallback that reaches the terminal regardless of keyboard layout.
            try self.set.put(
                alloc,
                .{ .key = .{ .physical = .backslash }, .mods = .{ .ctrl = true, .shift = true } },
                .{ .new_split = .right },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .unicode = 'e' }, .mods = .{ .ctrl = true, .shift = true } },
                .{ .new_split = .down },
            );
            try self.set.putFlags(
                alloc,
                .{ .key = .{ .unicode = '[' }, .mods = .{ .ctrl = true, .super = true } },
                .{ .goto_split = .previous },
                .{ .performable = true },
            );
            try self.set.putFlags(
                alloc,
                .{ .key = .{ .unicode = ']' }, .mods = .{ .ctrl = true, .super = true } },
                .{ .goto_split = .next },
                .{ .performable = true },
            );
            // Narrator reserves Ctrl+Alt+Arrow for table navigation and
            // consumes those chords before the terminal sees them. Match the
            // native Windows Terminal convention on Windows so pane focus
            // remains available while a screen reader is running.
            const split_focus_mods: inputpkg.Mods = if (comptime builtin.target.os.tag == .windows)
                .{ .alt = true }
            else
                .{ .ctrl = true, .alt = true };
            try self.set.putFlags(
                alloc,
                .{ .key = .{ .physical = .arrow_up }, .mods = split_focus_mods },
                .{ .goto_split = .up },
                .{ .performable = true },
            );
            try self.set.putFlags(
                alloc,
                .{ .key = .{ .physical = .arrow_down }, .mods = split_focus_mods },
                .{ .goto_split = .down },
                .{ .performable = true },
            );
            try self.set.putFlags(
                alloc,
                .{ .key = .{ .physical = .arrow_left }, .mods = split_focus_mods },
                .{ .goto_split = .left },
                .{ .performable = true },
            );
            try self.set.putFlags(
                alloc,
                .{ .key = .{ .physical = .arrow_right }, .mods = split_focus_mods },
                .{ .goto_split = .right },
                .{ .performable = true },
            );

            // Resizing splits
            try self.set.putFlags(
                alloc,
                .{ .key = .{ .physical = .arrow_up }, .mods = .{ .super = true, .ctrl = true, .shift = true } },
                .{ .resize_split = .{ .up, 10 } },
                .{ .performable = true },
            );
            try self.set.putFlags(
                alloc,
                .{ .key = .{ .physical = .arrow_down }, .mods = .{ .super = true, .ctrl = true, .shift = true } },
                .{ .resize_split = .{ .down, 10 } },
                .{ .performable = true },
            );
            try self.set.putFlags(
                alloc,
                .{ .key = .{ .physical = .arrow_left }, .mods = .{ .super = true, .ctrl = true, .shift = true } },
                .{ .resize_split = .{ .left, 10 } },
                .{ .performable = true },
            );
            try self.set.putFlags(
                alloc,
                .{ .key = .{ .physical = .arrow_right }, .mods = .{ .super = true, .ctrl = true, .shift = true } },
                .{ .resize_split = .{ .right, 10 } },
                .{ .performable = true },
            );

            // Viewport scrolling
            try self.set.put(
                alloc,
                .{ .key = .{ .physical = .home }, .mods = .{ .shift = true } },
                .{ .scroll_to_top = {} },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .physical = .end }, .mods = .{ .shift = true } },
                .{ .scroll_to_bottom = {} },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .physical = .page_up }, .mods = .{ .shift = true } },
                .{ .scroll_page_up = {} },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .physical = .page_down }, .mods = .{ .shift = true } },
                .{ .scroll_page_down = {} },
            );

            // Semantic prompts
            try self.set.put(
                alloc,
                .{ .key = .{ .physical = .page_up }, .mods = .{ .shift = true, .ctrl = true } },
                .{ .jump_to_prompt = -1 },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .physical = .page_down }, .mods = .{ .shift = true, .ctrl = true } },
                .{ .jump_to_prompt = 1 },
            );
            // `insert_last_command` deliberately has no default binding:
            // `ctrl+shift+r`, the obvious chord for it, is what our own
            // getting-started guide shows users rebinding to reload_config.
            // It stays available from the command palette and user keybinds.
            // `copy_last_command_output` is palette-only by default on
            // Windows: Ctrl+Shift+Y is redo, paired with Ctrl+Shift+Z undo.

            // Search
            try self.set.putFlags(
                alloc,
                .{ .key = .{ .unicode = 'f' }, .mods = .{ .ctrl = true, .shift = true } },
                .start_search,
                .{ .performable = true },
            );
            try self.set.putFlags(
                alloc,
                .{ .key = .{ .physical = .escape } },
                .end_search,
                .{ .performable = true },
            );

            // Inspector, matching Chromium
            try self.set.put(
                alloc,
                .{ .key = .{ .unicode = 'i' }, .mods = .{ .shift = true, .ctrl = true } },
                .{ .inspector = .toggle },
            );

            // Terminal
            try self.set.put(
                alloc,
                .{ .key = .{ .unicode = 'a' }, .mods = .{ .shift = true, .ctrl = true } },
                .{ .select_all = {} },
            );

            // Selection clipboard paste. Windows has no selection clipboard, so
            // there `shift+insert` stays the clipboard paste added above; a
            // later `paste_from_selection` here replaced it and, doing
            // nothing, swallowed the key.
            if (comptime builtin.target.os.tag != .windows) {
                try self.set.put(
                    alloc,
                    .{ .key = .{ .physical = .insert }, .mods = .{ .shift = true } },
                    .{ .paste_from_selection = {} },
                );
            }
        }
        {
            // On macOS we default to super but everywhere else
            // is alt.
            const mods: inputpkg.Mods = if (builtin.target.os.tag.isDarwin())
                .{ .super = true }
            else
                .{ .alt = true };

            // Cmd/Alt+N for goto tab N
            const start: u21 = '1';
            const end: u21 = '8';
            comptime var i: u21 = start;
            inline while (i <= end) : (i += 1) {
                // We register BOTH the physical `digit_N` key and the unicode
                // `N` key. This allows most keyboard layouts to work with
                // this shortcut. Namely, AZERTY doesn't produce unicode `N`
                // for their digit keys (they're on shifted keys on the same
                // physical keys).

                try self.set.putFlags(
                    alloc,
                    .{
                        .key = .{ .physical = @field(
                            inputpkg.Key,
                            std.fmt.comptimePrint("digit_{u}", .{i}),
                        ) },
                        .mods = mods,
                    },
                    .{ .goto_tab = (i - start) + 1 },
                    .{
                        // On macOS we keep this not performable so that the
                        // keyboard shortcuts in tabs work. In the future the
                        // correct fix is to fix the reverse mapping lookup
                        // to allow us to lookup performable keybinds
                        // conditionally.
                        .performable = !builtin.target.os.tag.isDarwin(),
                    },
                );

                // Important: this must be the LAST binding set so that the
                // libghostty trigger API returns this one for the action,
                // so that things like the macOS tab bar key equivalent label
                // work properly.
                try self.set.putFlags(
                    alloc,
                    .{
                        .key = .{ .unicode = i },
                        .mods = mods,
                    },
                    .{ .goto_tab = (i - start) + 1 },
                    .{
                        .performable = !builtin.target.os.tag.isDarwin(),
                    },
                );
            }
            try self.set.putFlags(
                alloc,
                .{
                    .key = .{ .unicode = '9' },
                    .mods = mods,
                },
                .{ .last_tab = {} },
                .{
                    // See comment above with the numeric goto_tab
                    .performable = !builtin.target.os.tag.isDarwin(),
                },
            );
        }

        // Toggle fullscreen. F11 is the Windows convention (every browser,
        // Windows Terminal). Ctrl+Enter and Alt+Enter stay unbound there: a
        // program tells Ctrl+Enter from Enter now (Win32 input mode records),
        // and Alt+Enter is a TUI chord.
        if (comptime builtin.target.os.tag == .windows) {
            try self.set.put(
                alloc,
                .{ .key = .{ .physical = .f11 } },
                .{ .toggle_fullscreen = {} },
            );
        } else {
            try self.set.put(
                alloc,
                .{ .key = .{ .physical = .enter }, .mods = inputpkg.ctrlOrSuper(.{}) },
                .{ .toggle_fullscreen = {} },
            );
        }

        // Toggle zoom a split
        try self.set.put(
            alloc,
            .{ .key = .{ .physical = .enter }, .mods = inputpkg.ctrlOrSuper(.{ .shift = true }) },
            .{ .toggle_split_zoom = {} },
        );

        // Toggle command palette, matches VSCode
        try self.set.put(
            alloc,
            .{ .key = .{ .unicode = 'p' }, .mods = inputpkg.ctrlOrSuper(.{ .shift = true }) },
            .toggle_command_palette,
        );

        // Quick select. Ctrl+Shift+Space is otherwise unbound by defaults.
        try self.set.put(
            alloc,
            .{ .key = .{ .physical = .space }, .mods = .{ .ctrl = true, .shift = true } },
            .toggle_quick_select,
        );

        // Keyboard focus-region cycle. It is the only keyboard path into the
        // tab strip, the docked search controls, and the host banner. Ctrl+F6
        // / Ctrl+Shift+F6 is the Windows chord for moving between the windows
        // of an application; a bare F6 belongs to the program in the pane
        // (htop's nice, Midnight Commander's move, vim mappings).
        try self.set.put(
            alloc,
            .{ .key = .{ .physical = .f6 }, .mods = .{ .ctrl = true } },
            .{ .cycle_focus_region = .next },
        );
        try self.set.put(
            alloc,
            .{ .key = .{ .physical = .f6 }, .mods = .{ .ctrl = true, .shift = true } },
            .{ .cycle_focus_region = .previous },
        );

        // Undo and redo, and search navigation, on Windows. All are
        // performable: with nothing to undo, redo or navigate the chord goes to
        // the program in the pane (F3 is Midnight Commander's view and htop's
        // search). Copy last command output remains in the command palette.
        if (comptime builtin.target.os.tag == .windows) {
            try self.set.putFlags(
                alloc,
                .{ .key = .{ .unicode = 'z' }, .mods = .{ .ctrl = true, .shift = true } },
                .{ .undo = {} },
                .{ .performable = true },
            );
            try self.set.putFlags(
                alloc,
                .{ .key = .{ .unicode = 'y' }, .mods = .{ .ctrl = true, .shift = true } },
                .{ .redo = {} },
                .{ .performable = true },
            );
            // F3 does what Enter does in the docked search bar: the next match
            // down. Shift+F3 does what Shift+Enter does.
            try self.set.putFlags(
                alloc,
                .{ .key = .{ .physical = .f3 } },
                .{ .navigate_search = .previous },
                .{ .performable = true },
            );
            try self.set.putFlags(
                alloc,
                .{ .key = .{ .physical = .f3 }, .mods = .{ .shift = true } },
                .{ .navigate_search = .next },
                .{ .performable = true },
            );
        }

        // Copy mode. The named table is intentionally user-customizable, but
        // its defaults consume every otherwise-unbound key so modal input can
        // never leak into the PTY.
        try self.set.put(
            alloc,
            .{ .key = .{ .unicode = 'x' }, .mods = .{ .ctrl = true, .shift = true } },
            .toggle_copy_mode,
        );
        const copy_mode = blk: {
            const gop = try self.tables.getOrPut(alloc, "copy_mode");
            std.debug.assert(!gop.found_existing);
            gop.key_ptr.* = try alloc.dupe(u8, "copy_mode");
            gop.value_ptr.* = .{};
            break :blk gop.value_ptr;
        };
        try copy_mode.put(alloc, .{ .key = .{ .unicode = 'h' } }, .{ .adjust_selection = .left });
        try copy_mode.put(alloc, .{ .key = .{ .unicode = 'j' } }, .{ .adjust_selection = .down });
        try copy_mode.put(alloc, .{ .key = .{ .unicode = 'k' } }, .{ .adjust_selection = .up });
        try copy_mode.put(alloc, .{ .key = .{ .unicode = 'l' } }, .{ .adjust_selection = .right });
        try copy_mode.put(alloc, .{ .key = .{ .physical = .arrow_left } }, .{ .adjust_selection = .left });
        try copy_mode.put(alloc, .{ .key = .{ .physical = .arrow_down } }, .{ .adjust_selection = .down });
        try copy_mode.put(alloc, .{ .key = .{ .physical = .arrow_up } }, .{ .adjust_selection = .up });
        try copy_mode.put(alloc, .{ .key = .{ .physical = .arrow_right } }, .{ .adjust_selection = .right });
        try copy_mode.put(alloc, .{ .key = .{ .physical = .page_up } }, .{ .adjust_selection = .page_up });
        try copy_mode.put(alloc, .{ .key = .{ .physical = .page_down } }, .{ .adjust_selection = .page_down });
        try copy_mode.put(alloc, .{ .key = .{ .unicode = 'u' }, .mods = .{ .ctrl = true } }, .{ .adjust_selection = .page_up });
        try copy_mode.put(alloc, .{ .key = .{ .unicode = 'd' }, .mods = .{ .ctrl = true } }, .{ .adjust_selection = .page_down });
        try copy_mode.put(alloc, .{ .key = .{ .physical = .home } }, .{ .adjust_selection = .home });
        try copy_mode.put(alloc, .{ .key = .{ .physical = .end } }, .{ .adjust_selection = .end });
        try copy_mode.put(alloc, .{ .key = .{ .unicode = 'g' } }, .{ .adjust_selection = .home });
        try copy_mode.put(alloc, .{ .key = .{ .unicode = 'g' }, .mods = .{ .shift = true } }, .{ .adjust_selection = .end });
        try copy_mode.put(alloc, .{ .key = .{ .unicode = '0' } }, .{ .adjust_selection = .beginning_of_line });
        try copy_mode.put(alloc, .{ .key = .{ .unicode = '4' }, .mods = .{ .shift = true } }, .{ .adjust_selection = .end_of_line });
        try copy_mode.put(alloc, .{ .key = .{ .physical = .escape } }, .toggle_copy_mode);
        try copy_mode.put(alloc, .{ .key = .{ .unicode = 'q' } }, .toggle_copy_mode);
        try copy_mode.put(alloc, .{ .key = .{ .unicode = 'y' } }, .{ .copy_to_clipboard = .mixed });
        try copy_mode.put(alloc, .{ .key = .{ .physical = .enter } }, .{ .copy_to_clipboard = .mixed });
        try copy_mode.put(alloc, .{ .key = .catch_all }, .ignore);

        // Mac-specific keyboard bindings.
        if (comptime builtin.target.os.tag.isDarwin()) {
            try self.set.put(
                alloc,
                .{ .key = .{ .unicode = 'q' }, .mods = .{ .super = true } },
                .{ .quit = {} },
            );
            try self.set.putFlags(
                alloc,
                .{ .key = .{ .unicode = 'k' }, .mods = .{ .super = true } },
                .{ .clear_screen = {} },
                .{ .performable = true },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .unicode = 'a' }, .mods = .{ .super = true } },
                .{ .select_all = {} },
            );

            // Undo/redo
            try self.set.putFlags(
                alloc,
                .{ .key = .{ .unicode = 't' }, .mods = .{ .super = true, .shift = true } },
                .{ .undo = {} },
                .{ .performable = true },
            );
            try self.set.putFlags(
                alloc,
                .{ .key = .{ .unicode = 'z' }, .mods = .{ .super = true } },
                .{ .undo = {} },
                .{ .performable = true },
            );
            try self.set.putFlags(
                alloc,
                .{ .key = .{ .unicode = 'z' }, .mods = .{ .super = true, .shift = true } },
                .{ .redo = {} },
                .{ .performable = true },
            );

            // Viewport scrolling
            try self.set.put(
                alloc,
                .{ .key = .{ .physical = .home }, .mods = .{ .super = true } },
                .{ .scroll_to_top = {} },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .physical = .end }, .mods = .{ .super = true } },
                .{ .scroll_to_bottom = {} },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .physical = .page_up }, .mods = .{ .super = true } },
                .{ .scroll_page_up = {} },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .physical = .page_down }, .mods = .{ .super = true } },
                .{ .scroll_page_down = {} },
            );
            try self.set.putFlags(
                alloc,
                .{ .key = .{ .unicode = 'j' }, .mods = .{ .super = true } },
                .{ .scroll_to_selection = {} },
                .{ .performable = true },
            );

            // Semantic prompts
            try self.set.put(
                alloc,
                .{ .key = .{ .physical = .arrow_up }, .mods = .{ .super = true, .shift = true } },
                .{ .jump_to_prompt = -1 },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .physical = .arrow_down }, .mods = .{ .super = true, .shift = true } },
                .{ .jump_to_prompt = 1 },
            );

            // Mac windowing
            try self.set.put(
                alloc,
                .{ .key = .{ .unicode = 'n' }, .mods = .{ .super = true } },
                .{ .new_window = {} },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .unicode = 'w' }, .mods = .{ .super = true } },
                .{ .close_surface = {} },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .unicode = 'w' }, .mods = .{ .super = true, .alt = true } },
                .{ .close_tab = .this },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .unicode = 'w' }, .mods = .{ .super = true, .shift = true } },
                .{ .close_window = {} },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .unicode = 'w' }, .mods = .{ .super = true, .shift = true, .alt = true } },
                .{ .close_all_windows = {} },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .unicode = 't' }, .mods = .{ .super = true } },
                .{ .new_tab = {} },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .unicode = '[' }, .mods = .{ .super = true, .shift = true } },
                .{ .previous_tab = {} },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .unicode = ']' }, .mods = .{ .super = true, .shift = true } },
                .{ .next_tab = {} },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .unicode = 'd' }, .mods = .{ .super = true } },
                .{ .new_split = .right },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .unicode = 'd' }, .mods = .{ .super = true, .shift = true } },
                .{ .new_split = .down },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .unicode = '[' }, .mods = .{ .super = true } },
                .{ .goto_split = .previous },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .unicode = ']' }, .mods = .{ .super = true } },
                .{ .goto_split = .next },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .physical = .arrow_up }, .mods = .{ .super = true, .alt = true } },
                .{ .goto_split = .up },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .physical = .arrow_down }, .mods = .{ .super = true, .alt = true } },
                .{ .goto_split = .down },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .physical = .arrow_left }, .mods = .{ .super = true, .alt = true } },
                .{ .goto_split = .left },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .physical = .arrow_right }, .mods = .{ .super = true, .alt = true } },
                .{ .goto_split = .right },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .physical = .arrow_up }, .mods = .{ .super = true, .ctrl = true } },
                .{ .resize_split = .{ .up, 10 } },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .physical = .arrow_down }, .mods = .{ .super = true, .ctrl = true } },
                .{ .resize_split = .{ .down, 10 } },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .physical = .arrow_left }, .mods = .{ .super = true, .ctrl = true } },
                .{ .resize_split = .{ .left, 10 } },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .physical = .arrow_right }, .mods = .{ .super = true, .ctrl = true } },
                .{ .resize_split = .{ .right, 10 } },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .unicode = '=' }, .mods = .{ .super = true, .ctrl = true } },
                .{ .equalize_splits = {} },
            );

            // Jump to prompt, matches Terminal.app
            try self.set.put(
                alloc,
                .{ .key = .{ .physical = .arrow_up }, .mods = .{ .super = true } },
                .{ .jump_to_prompt = -1 },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .physical = .arrow_down }, .mods = .{ .super = true } },
                .{ .jump_to_prompt = 1 },
            );

            // Search
            try self.set.putFlags(
                alloc,
                .{ .key = .{ .unicode = 'f' }, .mods = .{ .super = true } },
                .start_search,
                .{ .performable = true },
            );
            try self.set.putFlags(
                alloc,
                .{ .key = .{ .unicode = 'e' }, .mods = .{ .super = true } },
                .search_selection,
                .{ .performable = true },
            );
            try self.set.putFlags(
                alloc,
                .{ .key = .{ .unicode = 'f' }, .mods = .{ .super = true, .shift = true } },
                .end_search,
                .{ .performable = true },
            );
            try self.set.putFlags(
                alloc,
                .{ .key = .{ .physical = .escape } },
                .end_search,
                .{ .performable = true },
            );
            try self.set.putFlags(
                alloc,
                .{ .key = .{ .unicode = 'g' }, .mods = .{ .super = true } },
                .{ .navigate_search = .next },
                .{ .performable = true },
            );
            try self.set.putFlags(
                alloc,
                .{ .key = .{ .unicode = 'g' }, .mods = .{ .super = true, .shift = true } },
                .{ .navigate_search = .previous },
                .{ .performable = true },
            );

            // Inspector, matching Chromium
            try self.set.put(
                alloc,
                .{ .key = .{ .unicode = 'i' }, .mods = .{ .alt = true, .super = true } },
                .{ .inspector = .toggle },
            );

            // Alternate keybind, common to Mac programs
            try self.set.put(
                alloc,
                .{ .key = .{ .unicode = 'f' }, .mods = .{ .super = true, .ctrl = true } },
                .{ .toggle_fullscreen = {} },
            );

            // Selection clipboard paste, matches Terminal.app
            try self.set.put(
                alloc,
                .{ .key = .{ .unicode = 'v' }, .mods = .{ .super = true, .shift = true } },
                .{ .paste_from_selection = {} },
            );

            // "Natural text editing" keybinds. This forces these keys to go back
            // to legacy encoding (not fixterms). It seems macOS users more than
            // others are used to these keys so we set them as defaults. If
            // people want to get back to the fixterm encoding they can set
            // the keybinds to `unbind`.
            try self.set.put(
                alloc,
                .{ .key = .{ .physical = .arrow_right }, .mods = .{ .super = true } },
                .{ .text = "\\x05" },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .physical = .arrow_left }, .mods = .{ .super = true } },
                .{ .text = "\\x01" },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .physical = .backspace }, .mods = .{ .super = true } },
                .{ .text = "\\x15" },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .physical = .arrow_left }, .mods = .{ .alt = true } },
                .{ .esc = "b" },
            );
            try self.set.put(
                alloc,
                .{ .key = .{ .physical = .arrow_right }, .mods = .{ .alt = true } },
                .{ .esc = "f" },
            );
        }
    }

    pub fn parseCLI(self: *Keybinds, alloc: Allocator, input: ?[]const u8) !void {
        var copy: ?[]u8 = null;
        const value = value: {
            const value = input orelse return error.ValueRequired;

            // If we don't have a colon, use the value as-is, no copy
            if (std.mem.indexOf(u8, value, ":") == null)
                break :value value;

            // If we have a colon, we copy the whole value for now. We could
            // do this more efficiently later if we wanted to.
            const buf = try alloc.alloc(u8, value.len);
            copy = buf;

            @memcpy(buf, value);
            break :value buf;
        };
        errdefer if (copy) |v| alloc.free(v);

        // Check for special values
        if (value.len == 0) {
            log.info("config has 'keybind =', using default keybinds", .{});
            try self.init(alloc);
            return;
        }

        if (std.mem.eql(u8, value, "clear")) {
            // We don't clear the memory because its in the arena and unlikely
            // to be free-able anyways (since arenas can only clear the last
            // allocated value). This isn't a memory leak because the arena
            // will be freed when the config is freed.
            log.info("config has 'keybind = clear', all keybinds cleared", .{});
            self.set = .{};
            self.tables = .empty;
            self.chain_target = .root;
            return;
        }

        // Check for table syntax: "name/" or "name/binding"
        // We look for '/' only before the first '=' to avoid matching
        // action arguments like "foo=text:/hello".
        const eq_idx = std.mem.indexOfScalar(u8, value, '=') orelse value.len;
        if (std.mem.indexOfScalar(u8, value[0..eq_idx], '/')) |slash_idx| table: {
            const table_name = value[0..slash_idx];

            // Length zero is valid, so you can set `/=action` for the slash key
            if (table_name.len == 0) break :table;

            // Ignore '+', '>' because they can be part of sequences and
            // triggers. This lets things like `ctrl+/=action` work.
            if (std.mem.indexOfAny(
                u8,
                table_name,
                "+>",
            ) != null) break :table;

            const binding = value[slash_idx + 1 ..];

            // Get or create the table
            const gop = try self.tables.getOrPut(alloc, table_name);
            if (!gop.found_existing) {
                // We need to copy our table name into the arena
                // for valid lookups later.
                gop.key_ptr.* = try alloc.dupe(u8, table_name);
                gop.value_ptr.* = .{};
            }

            // If there's no binding after the slash, this is a table
            // definition/clear command
            if (binding.len == 0) {
                log.debug("config has 'keybind = {s}/', table cleared", .{table_name});
                gop.value_ptr.* = .{};
                self.chain_target = .root;
                return;
            }

            // Chains are only allowed at the root level. Their target is
            // tracked globally by parse order in `self.chain_target`.
            if (std.mem.startsWith(u8, binding, "chain=")) {
                return error.InvalidFormat;
            }

            // Parse and add the binding to the table
            try gop.value_ptr.parseAndPut(alloc, binding);
            self.chain_target = .{ .table = gop.key_ptr.* };
            return;
        }

        if (std.mem.startsWith(u8, value, "chain=")) {
            switch (self.chain_target) {
                .root => try self.set.parseAndPut(alloc, value),
                .table => |table_name| {
                    const table = self.tables.getPtr(table_name) orelse {
                        self.chain_target = .root;
                        return error.InvalidFormat;
                    };
                    try table.parseAndPut(alloc, value);
                },
            }
            return;
        }

        // Parse into default set
        try self.set.parseAndPut(alloc, value);
        self.chain_target = .root;
    }

    /// Deep copy of the struct. Required by Config.
    pub fn clone(self: *const Keybinds, alloc: Allocator) Allocator.Error!Keybinds {
        var tables: std.StringArrayHashMapUnmanaged(inputpkg.Binding.Set) = .empty;
        try tables.ensureTotalCapacity(alloc, @intCast(self.tables.count()));
        var it = self.tables.iterator();
        while (it.next()) |entry| {
            const key = try alloc.dupe(u8, entry.key_ptr.*);
            tables.putAssumeCapacity(key, try entry.value_ptr.clone(alloc));
        }

        return .{
            .set = try self.set.clone(alloc),
            .tables = tables,
        };
    }

    /// Compare if two of our value are requal. Required by Config.
    pub fn equal(self: Keybinds, other: Keybinds) bool {
        if (!equalSet(&self.set, &other.set)) return false;

        // Compare tables
        if (self.tables.count() != other.tables.count()) return false;

        var it = self.tables.iterator();
        while (it.next()) |entry| {
            const other_set = other.tables.get(entry.key_ptr.*) orelse return false;
            if (!equalSet(entry.value_ptr, &other_set)) return false;
        }

        return true;
    }

    fn equalSet(
        self: *const inputpkg.Binding.Set,
        other: *const inputpkg.Binding.Set,
    ) bool {
        // Two keybinds are considered equal if their primary bindings
        // are the same. We don't compare reverse mappings and such.
        const self_map = &self.bindings;
        const other_map = &other.bindings;

        // If the count of mappings isn't identical they can't be equal
        if (self_map.count() != other_map.count()) return false;

        var it = self_map.iterator();
        while (it.next()) |self_entry| {
            // If the trigger isn't in the other map, they can't be equal
            const other_entry = other_map.getEntry(self_entry.key_ptr.*) orelse
                return false;

            // If the entry types are different, they can't be equal
            if (std.meta.activeTag(self_entry.value_ptr.*) !=
                std.meta.activeTag(other_entry.value_ptr.*)) return false;

            switch (self_entry.value_ptr.*) {
                // They're equal if both leader sets are equal.
                .leader => if (!equalSet(
                    self_entry.value_ptr.*.leader,
                    other_entry.value_ptr.*.leader,
                )) return false,

                // Actions are compared by field directly
                .leaf => {
                    const self_leaf = self_entry.value_ptr.*.leaf;
                    const other_leaf = other_entry.value_ptr.*.leaf;

                    if (!deepEqual(
                        inputpkg.Binding.Set.Leaf,
                        self_leaf,
                        other_leaf,
                    )) return false;
                },

                .leaf_chained => {
                    const self_chain = self_entry.value_ptr.*.leaf_chained;
                    const other_chain = other_entry.value_ptr.*.leaf_chained;

                    if (self_chain.flags != other_chain.flags) return false;
                    if (self_chain.actions.items.len != other_chain.actions.items.len) return false;
                    for (self_chain.actions.items, other_chain.actions.items) |a1, a2| {
                        if (!deepEqual(
                            inputpkg.Binding.Action,
                            a1,
                            a2,
                        )) return false;
                    }
                },
            }
        }

        return true;
    }

    /// Like formatEntry but has an option to include docs.
    pub fn formatEntryDocs(self: Keybinds, formatter: formatterpkg.EntryFormatter, docs: bool) !void {
        if (self.set.bindings.count() == 0 and self.tables.count() == 0) {
            try formatter.formatEntry(void, {});
            return;
        }

        var buf: [1024]u8 = undefined;

        // Format root set bindings
        var iter = self.set.bindings.iterator();
        while (iter.next()) |next| {
            const k = next.key_ptr.*;
            const v = next.value_ptr.*;
            if (docs) try formatActionDocsForValue(formatter, v);

            var writer: std.Io.Writer = .fixed(&buf);
            writer.print("{f}", .{k}) catch return error.OutOfMemory;
            try v.formatEntries(&writer, formatter);
        }

        // Format table bindings
        var table_iter = self.tables.iterator();
        while (table_iter.next()) |table_entry| {
            const table_name = table_entry.key_ptr.*;
            const table_set = table_entry.value_ptr.*;

            var binding_iter = table_set.bindings.iterator();
            while (binding_iter.next()) |next| {
                const k = next.key_ptr.*;
                const v = next.value_ptr.*;
                if (docs) try formatActionDocsForValue(formatter, v);

                var writer: std.Io.Writer = .fixed(&buf);
                writer.print("{s}/{f}", .{ table_name, k }) catch return error.OutOfMemory;
                try v.formatEntries(&writer, formatter);
            }
        }
    }

    fn formatActionDocsForValue(
        formatter: formatterpkg.EntryFormatter,
        value: inputpkg.Binding.Set.Value,
    ) !void {
        switch (value) {
            .leader => {},
            .leaf => |leaf| try formatActionDocs(formatter, leaf.action),
            .leaf_chained => |leaf| {
                for (leaf.actions.items) |action| {
                    try formatActionDocs(formatter, action);
                }
            },
        }
    }

    fn formatActionDocs(
        formatter: formatterpkg.EntryFormatter,
        action: inputpkg.Binding.Action,
    ) !void {
        try formatter.writer.writeAll("\n");
        const name = @tagName(action);
        inline for (@typeInfo(help_strings.KeybindAction).@"struct".decl_names) |decl| {
            if (std.mem.eql(u8, decl, name)) {
                const help = @field(help_strings.KeybindAction, decl);
                try formatter.writer.writeAll("# " ++ decl ++ "\n");
                var lines = std.mem.splitScalar(u8, help, '\n');
                while (lines.next()) |line| {
                    try formatter.writer.writeAll("#   ");
                    try formatter.writer.writeAll(line);
                    try formatter.writer.writeAll("\n");
                }
                break;
            }
        }
    }

    /// Used by Formatter
    pub fn formatEntry(self: Keybinds, formatter: formatterpkg.EntryFormatter) !void {
        try self.formatEntryDocs(formatter, false);
    }

    test "parseCLI" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var set: Keybinds = .{};
        try set.parseCLI(alloc, "shift+a=copy_to_clipboard");
        try set.parseCLI(alloc, "shift+a=csi:hello");
    }

    test "formatConfig single" {
        const testing = std.testing;
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();

        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var list: Keybinds = .{};
        try list.parseCLI(alloc, "shift+a=csi:hello");
        try list.formatEntry(formatterpkg.entryFormatter("a", &buf.writer));
        try std.testing.expectEqualSlices(u8, "a = shift+a=csi:hello\n", buf.written());
    }

    // Regression test for https://github.com/ghostty-org/ghostty/issues/2734
    test "formatConfig multiple items" {
        const testing = std.testing;
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();

        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var list: Keybinds = .{};
        try list.parseCLI(alloc, "ctrl+z>1=goto_tab:1");
        try list.parseCLI(alloc, "ctrl+z>2=goto_tab:2");
        try list.formatEntry(formatterpkg.entryFormatter("keybind", &buf.writer));

        // Note they turn into translated keys because they match
        // their ASCII mapping.
        const want =
            \\keybind = ctrl+z>1=goto_tab:1
            \\keybind = ctrl+z>2=goto_tab:2
            \\
        ;
        try std.testing.expectEqualStrings(want, buf.written());
    }

    test "formatConfig multiple items nested" {
        const testing = std.testing;
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();

        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var list: Keybinds = .{};
        try list.parseCLI(alloc, "ctrl+a>ctrl+b>n=new_window");
        try list.parseCLI(alloc, "ctrl+a>ctrl+b>w=close_window");
        try list.parseCLI(alloc, "ctrl+a>ctrl+c>t=new_tab");
        try list.parseCLI(alloc, "ctrl+b>ctrl+d>a=previous_tab");
        try list.formatEntry(formatterpkg.entryFormatter("a", &buf.writer));

        // NB: This does not currently retain the order of the keybinds.
        const want =
            \\a = ctrl+a>ctrl+b>n=new_window
            \\a = ctrl+a>ctrl+b>w=close_window
            \\a = ctrl+a>ctrl+c>t=new_tab
            \\a = ctrl+b>ctrl+d>a=previous_tab
            \\
        ;
        try std.testing.expectEqualStrings(want, buf.written());
    }

    test "parseCLI table definition" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var keybinds: Keybinds = .{};

        // Define a table by adding a binding to it
        try keybinds.parseCLI(alloc, "foo/shift+a=copy_to_clipboard");
        try testing.expectEqual(1, keybinds.tables.count());
        try testing.expect(keybinds.tables.contains("foo"));

        const table = keybinds.tables.get("foo").?;
        try testing.expectEqual(1, table.bindings.count());
    }

    test "parseCLI table clear" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var keybinds: Keybinds = .{};

        // Add a binding to a table
        try keybinds.parseCLI(alloc, "foo/shift+a=copy_to_clipboard");
        try testing.expectEqual(1, keybinds.tables.get("foo").?.bindings.count());

        // Clear the table with "foo/"
        try keybinds.parseCLI(alloc, "foo/");
        try testing.expectEqual(0, keybinds.tables.get("foo").?.bindings.count());
    }

    test "parseCLI table multiple bindings" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var keybinds: Keybinds = .{};

        try keybinds.parseCLI(alloc, "foo/shift+a=copy_to_clipboard");
        try keybinds.parseCLI(alloc, "foo/shift+b=paste_from_clipboard");
        try keybinds.parseCLI(alloc, "bar/ctrl+c=close_window");

        try testing.expectEqual(2, keybinds.tables.count());
        try testing.expectEqual(2, keybinds.tables.get("foo").?.bindings.count());
        try testing.expectEqual(1, keybinds.tables.get("bar").?.bindings.count());
    }

    test "parseCLI table does not affect root set" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var keybinds: Keybinds = .{};

        try keybinds.parseCLI(alloc, "shift+a=copy_to_clipboard");
        try keybinds.parseCLI(alloc, "foo/shift+b=paste_from_clipboard");

        // Root set should have the first binding
        try testing.expectEqual(1, keybinds.set.bindings.count());
        // Table should have the second binding
        try testing.expectEqual(1, keybinds.tables.get("foo").?.bindings.count());
    }

    test "parseCLI table empty name is invalid" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var keybinds: Keybinds = .{};
        try testing.expectError(error.InvalidFormat, keybinds.parseCLI(alloc, "/shift+a=copy_to_clipboard"));
    }

    test "parseCLI table with key sequence" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var keybinds: Keybinds = .{};

        // Key sequences should work within tables
        try keybinds.parseCLI(alloc, "foo/ctrl+a>ctrl+b=new_window");

        const table = keybinds.tables.get("foo").?;
        try testing.expectEqual(1, table.bindings.count());
    }

    test "parseCLI slash in action argument is not a table" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var keybinds: Keybinds = .{};

        // A slash after the = should not be interpreted as a table delimiter
        try keybinds.parseCLI(alloc, "ctrl+a=text:/hello");

        // Should be in root set, not a table
        try testing.expectEqual(1, keybinds.set.bindings.count());
        try testing.expectEqual(0, keybinds.tables.count());
    }

    test "parseCLI slash as key with modifier is not a table" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var keybinds: Keybinds = .{};

        // ctrl+/ should be parsed as a keybind with '/' as the key, not a table
        try keybinds.parseCLI(alloc, "ctrl+/=text:foo");

        // Should be in root set, not a table
        try testing.expectEqual(1, keybinds.set.bindings.count());
        try testing.expectEqual(0, keybinds.tables.count());
    }

    test "parseCLI shift+slash as key is not a table" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var keybinds: Keybinds = .{};

        // shift+/ should be parsed as a keybind, not a table
        try keybinds.parseCLI(alloc, "shift+/=ignore");

        // Should be in root set, not a table
        try testing.expectEqual(1, keybinds.set.bindings.count());
        try testing.expectEqual(0, keybinds.tables.count());
    }

    test "parseCLI bare slash as key is not a table" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var keybinds: Keybinds = .{};

        // Bare / as a key should work (empty table name is rejected)
        try keybinds.parseCLI(alloc, "/=text:foo");

        // Should be in root set, not a table
        try testing.expectEqual(1, keybinds.set.bindings.count());
        try testing.expectEqual(0, keybinds.tables.count());
    }

    test "parseCLI slash in key sequence is not a table" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var keybinds: Keybinds = .{};

        // Key sequence ending with / should work
        try keybinds.parseCLI(alloc, "ctrl+a>ctrl+/=new_window");

        // Should be in root set, not a table
        try testing.expectEqual(1, keybinds.set.bindings.count());
        try testing.expectEqual(0, keybinds.tables.count());
    }

    test "parseCLI table with slash in binding" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var keybinds: Keybinds = .{};

        // Table with a binding that uses / as the key
        try keybinds.parseCLI(alloc, "mytable//=text:foo");

        // Should be in the table
        try testing.expectEqual(0, keybinds.set.bindings.count());
        try testing.expectEqual(1, keybinds.tables.count());
        try testing.expect(keybinds.tables.contains("mytable"));
        try testing.expectEqual(1, keybinds.tables.get("mytable").?.bindings.count());
    }

    test "parseCLI table with sequence containing slash" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var keybinds: Keybinds = .{};

        // Table with a key sequence that ends with /
        try keybinds.parseCLI(alloc, "mytable/a>/=new_window");

        // Should be in the table
        try testing.expectEqual(0, keybinds.set.bindings.count());
        try testing.expectEqual(1, keybinds.tables.count());
        try testing.expect(keybinds.tables.contains("mytable"));
    }

    test "parseCLI chain without prior parsed binding is invalid" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var keybinds: Keybinds = .{};

        try testing.expectError(
            error.InvalidFormat,
            keybinds.parseCLI(alloc, "chain=new_tab"),
        );
    }

    test "parseCLI table chain syntax is invalid" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var keybinds: Keybinds = .{};

        try keybinds.parseCLI(alloc, "foo/a=text:hello");
        try testing.expectError(
            error.InvalidFormat,
            keybinds.parseCLI(alloc, "foo/chain=deactivate_key_table"),
        );
    }

    test "parseCLI chain applies to most recent table binding" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var keybinds: Keybinds = .{};

        try keybinds.parseCLI(alloc, "ctrl+n=activate_key_table:foo");
        try keybinds.parseCLI(alloc, "foo/a=text:hello");
        try keybinds.parseCLI(alloc, "chain=deactivate_key_table");

        const root_entry = keybinds.set.get(.{
            .mods = .{ .ctrl = true },
            .key = .{ .unicode = 'n' },
        }).?.value_ptr.*;
        try testing.expect(root_entry == .leaf);
        try testing.expect(root_entry.leaf.action == .activate_key_table);

        const foo_entry = keybinds.tables.get("foo").?.get(.{
            .key = .{ .unicode = 'a' },
        }).?.value_ptr.*;
        try testing.expect(foo_entry == .leaf_chained);
        try testing.expectEqual(@as(usize, 2), foo_entry.leaf_chained.actions.items.len);
        try testing.expect(foo_entry.leaf_chained.actions.items[0] == .text);
        try testing.expect(foo_entry.leaf_chained.actions.items[1] == .deactivate_key_table);
    }

    test "copy mode defaults are modal and keyboard driven" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();

        var keybinds: Keybinds = .{};
        try keybinds.init(arena.allocator());

        const root = keybinds.set.get(.{
            .mods = .{ .ctrl = true, .shift = true },
            .key = .{ .unicode = 'x' },
        }).?.value_ptr.*;
        try testing.expect(root == .leaf);
        try testing.expect(root.leaf.action == .toggle_copy_mode);

        const copy_mode = keybinds.tables.get("copy_mode").?;
        const move_left = copy_mode.get(.{
            .key = .{ .unicode = 'h' },
        }).?.value_ptr.*;
        try testing.expect(move_left == .leaf);
        try testing.expectEqual(
            inputpkg.Binding.Action{ .adjust_selection = .left },
            move_left.leaf.action,
        );

        const copy = copy_mode.get(.{
            .key = .{ .unicode = 'y' },
        }).?.value_ptr.*;
        try testing.expect(copy == .leaf);
        try testing.expect(copy.leaf.action == .copy_to_clipboard);

        const catch_all = copy_mode.get(.{
            .key = .catch_all,
        }).?.value_ptr.*;
        try testing.expect(catch_all == .leaf);
        try testing.expect(catch_all.leaf.action == .ignore);
    }

    test "Windows split defaults avoid Narrator table navigation chords" {
        if (builtin.target.os.tag != .windows) return error.SkipZigTest;

        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();

        var keybinds: Keybinds = .{};
        try keybinds.init(arena.allocator());

        const split_cases = [_]struct {
            key: u21,
            direction: inputpkg.Binding.Action.SplitDirection,
        }{
            .{ .key = 'o', .direction = .right },
            .{ .key = 'e', .direction = .down },
        };
        for (split_cases) |case| {
            const entry = keybinds.set.get(.{
                .mods = .{ .ctrl = true, .shift = true },
                .key = .{ .unicode = case.key },
            }).?.value_ptr.*;
            try testing.expect(entry == .leaf);
            try testing.expectEqual(
                inputpkg.Binding.Action{ .new_split = case.direction },
                entry.leaf.action,
            );

            const event_entry = keybinds.set.getEvent(.{
                .key = inputpkg.Key.fromASCII(@intCast(case.key)) orelse unreachable,
                .mods = .{ .ctrl = true, .shift = true },
                .unshifted_codepoint = case.key,
            }).?.value_ptr.*;
            try testing.expect(event_entry == .leaf);
            try testing.expectEqual(
                inputpkg.Binding.Action{ .new_split = case.direction },
                event_entry.leaf.action,
            );
        }

        const parsed_fallback = try inputpkg.Binding.Trigger.parse("ctrl+shift+backslash");
        try testing.expectEqual(inputpkg.Binding.Trigger{
            .mods = .{ .ctrl = true, .shift = true },
            .key = .{ .physical = .backslash },
        }, parsed_fallback);
        const fallback = keybinds.set.get(parsed_fallback).?.value_ptr.*;
        try testing.expect(fallback == .leaf);
        try testing.expectEqual(
            inputpkg.Binding.Action{ .new_split = .right },
            fallback.leaf.action,
        );
        const fallback_event = keybinds.set.getEvent(.{
            .key = .backslash,
            .mods = .{ .ctrl = true, .shift = true },
        }).?.value_ptr.*;
        try testing.expect(fallback_event == .leaf);
        try testing.expectEqual(
            inputpkg.Binding.Action{ .new_split = .right },
            fallback_event.leaf.action,
        );

        const focus_cases = [_]struct {
            key: inputpkg.Key,
            direction: inputpkg.SplitFocusDirection,
        }{
            .{ .key = .arrow_up, .direction = .up },
            .{ .key = .arrow_down, .direction = .down },
            .{ .key = .arrow_left, .direction = .left },
            .{ .key = .arrow_right, .direction = .right },
        };
        for (focus_cases) |case| {
            const alt = keybinds.set.get(.{
                .mods = .{ .alt = true },
                .key = .{ .physical = case.key },
            }).?.value_ptr.*;
            try testing.expect(alt == .leaf);
            try testing.expectEqual(
                inputpkg.Binding.Action{ .goto_split = case.direction },
                alt.leaf.action,
            );
            const alt_event = keybinds.set.getEvent(.{
                .key = case.key,
                .mods = .{ .alt = true },
            }).?.value_ptr.*;
            try testing.expect(alt_event == .leaf);
            try testing.expectEqual(
                inputpkg.Binding.Action{ .goto_split = case.direction },
                alt_event.leaf.action,
            );
            try testing.expect(keybinds.set.get(.{
                .mods = .{ .ctrl = true, .alt = true },
                .key = .{ .physical = case.key },
            }) == null);
        }
    }

    test "Windows last-command defaults preserve prompt navigation without conflicts" {
        if (builtin.target.os.tag != .windows) return error.SkipZigTest;

        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();

        var keybinds: Keybinds = .{};
        try keybinds.init(arena.allocator());

        const cases = [_]struct {
            trigger: inputpkg.Binding.Trigger,
            action: inputpkg.Binding.Action,
        }{
            .{
                .trigger = .{ .key = .{ .physical = .page_up }, .mods = .{ .shift = true, .ctrl = true } },
                .action = .{ .jump_to_prompt = -1 },
            },
            .{
                .trigger = .{ .key = .{ .physical = .page_down }, .mods = .{ .shift = true, .ctrl = true } },
                .action = .{ .jump_to_prompt = 1 },
            },
            .{
                .trigger = .{ .key = .{ .unicode = 'y' }, .mods = .{ .shift = true, .ctrl = true } },
                .action = .redo,
            },
        };

        for (cases) |case| {
            const entry = keybinds.set.get(case.trigger).?.value_ptr.*;
            try testing.expect(entry == .leaf);
            try testing.expectEqual(case.action, entry.leaf.action);
        }

        // Rerun is palette-only by default and must not claim ctrl+shift+r.
        try testing.expect(keybinds.set.get(.{
            .key = .{ .unicode = 'r' },
            .mods = .{ .shift = true, .ctrl = true },
        }) == null);
    }

    test "clone with tables" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var keybinds: Keybinds = .{};
        try keybinds.parseCLI(alloc, "shift+a=copy_to_clipboard");
        try keybinds.parseCLI(alloc, "foo/shift+b=paste_from_clipboard");
        try keybinds.parseCLI(alloc, "bar/ctrl+c=close_window");

        const cloned = try keybinds.clone(alloc);

        // Verify the clone has the same structure
        try testing.expectEqual(keybinds.set.bindings.count(), cloned.set.bindings.count());
        try testing.expectEqual(keybinds.tables.count(), cloned.tables.count());
        try testing.expectEqual(
            keybinds.tables.get("foo").?.bindings.count(),
            cloned.tables.get("foo").?.bindings.count(),
        );
        try testing.expectEqual(
            keybinds.tables.get("bar").?.bindings.count(),
            cloned.tables.get("bar").?.bindings.count(),
        );
    }

    test "equal with tables" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var keybinds1: Keybinds = .{};
        try keybinds1.parseCLI(alloc, "foo/shift+a=copy_to_clipboard");

        var keybinds2: Keybinds = .{};
        try keybinds2.parseCLI(alloc, "foo/shift+a=copy_to_clipboard");

        try testing.expect(keybinds1.equal(keybinds2));
    }

    test "equal with tables different table count" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var keybinds1: Keybinds = .{};
        try keybinds1.parseCLI(alloc, "foo/shift+a=copy_to_clipboard");

        var keybinds2: Keybinds = .{};
        try keybinds2.parseCLI(alloc, "foo/shift+a=copy_to_clipboard");
        try keybinds2.parseCLI(alloc, "bar/shift+b=paste_from_clipboard");

        try testing.expect(!keybinds1.equal(keybinds2));
    }

    test "equal with tables different table names" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var keybinds1: Keybinds = .{};
        try keybinds1.parseCLI(alloc, "foo/shift+a=copy_to_clipboard");

        var keybinds2: Keybinds = .{};
        try keybinds2.parseCLI(alloc, "bar/shift+a=copy_to_clipboard");

        try testing.expect(!keybinds1.equal(keybinds2));
    }

    test "equal with tables different bindings" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var keybinds1: Keybinds = .{};
        try keybinds1.parseCLI(alloc, "foo/shift+a=copy_to_clipboard");

        var keybinds2: Keybinds = .{};
        try keybinds2.parseCLI(alloc, "foo/shift+b=paste_from_clipboard");

        try testing.expect(!keybinds1.equal(keybinds2));
    }

    test "formatEntry with tables" {
        const testing = std.testing;
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();

        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var keybinds: Keybinds = .{};
        try keybinds.parseCLI(alloc, "foo/shift+a=csi:hello");
        try keybinds.formatEntry(formatterpkg.entryFormatter("keybind", &buf.writer));

        try testing.expectEqualStrings("keybind = foo/shift+a=csi:hello\n", buf.written());
    }

    test "formatEntry with tables and root set" {
        const testing = std.testing;
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();

        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var keybinds: Keybinds = .{};
        try keybinds.parseCLI(alloc, "shift+b=csi:world");
        try keybinds.parseCLI(alloc, "foo/shift+a=csi:hello");
        try keybinds.formatEntry(formatterpkg.entryFormatter("keybind", &buf.writer));

        const output = buf.written();
        try testing.expect(std.mem.indexOf(u8, output, "keybind = shift+b=csi:world\n") != null);
        try testing.expect(std.mem.indexOf(u8, output, "keybind = foo/shift+a=csi:hello\n") != null);
    }

    test "formatEntryDocs includes docs for root and table bindings" {
        const testing = std.testing;
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();

        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var keybinds: Keybinds = .{};
        try keybinds.parseCLI(alloc, "shift+a=copy_to_clipboard");
        try keybinds.parseCLI(alloc, "foo/shift+b=paste_from_clipboard");
        try keybinds.formatEntryDocs(formatterpkg.entryFormatter("keybind", &buf.writer), true);

        const output = buf.written();
        try testing.expect(std.mem.indexOf(u8, output, "# copy_to_clipboard\n") != null);
        try testing.expect(std.mem.indexOf(u8, output, "# paste_from_clipboard\n") != null);
        try testing.expect(std.mem.count(u8, output, "keybind = ") >= 2);
        try testing.expect(std.mem.indexOf(u8, output, "keybind = foo/") != null);
    }

    test "parseCLI clear clears tables" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var keybinds: Keybinds = .{};

        // Add bindings to root set and tables
        try keybinds.parseCLI(alloc, "shift+a=copy_to_clipboard");
        try keybinds.parseCLI(alloc, "foo/shift+b=paste_from_clipboard");
        try keybinds.parseCLI(alloc, "bar/ctrl+c=close_window");

        try testing.expectEqual(1, keybinds.set.bindings.count());
        try testing.expectEqual(2, keybinds.tables.count());

        // Clear all keybinds
        try keybinds.parseCLI(alloc, "clear");

        // Both root set and tables should be cleared
        try testing.expectEqual(0, keybinds.set.bindings.count());
        try testing.expectEqual(0, keybinds.tables.count());
    }

    test "parseCLI reset clears custom tables and restores default tables" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var keybinds: Keybinds = .{};

        // Add bindings to tables
        try keybinds.parseCLI(alloc, "foo/shift+a=copy_to_clipboard");
        try keybinds.parseCLI(alloc, "bar/shift+b=paste_from_clipboard");

        try testing.expectEqual(2, keybinds.tables.count());

        // Reset to defaults (empty value)
        try keybinds.parseCLI(alloc, "");

        // Custom tables should be cleared while built-in tables and root
        // bindings return to their defaults.
        try testing.expectEqual(1, keybinds.tables.count());
        try testing.expect(keybinds.tables.contains("copy_mode"));
        try testing.expect(keybinds.set.bindings.count() > 0);
    }
};

test "default Windows keybinds: clipboard, focus cycle, fullscreen, undo and search" {
    if (comptime builtin.os.tag != .windows) return error.SkipZigTest;
    const testing = std.testing;

    var cfg = try Config.default(testing.allocator);
    defer cfg.deinit();
    const set = &cfg.keybind.set;

    const Binding = inputpkg.Binding;
    const Case = struct {
        trigger: Binding.Trigger,
        action: Binding.Action,
        performable: bool = false,
    };
    const cases = [_]Case{
        // Shift+Insert pastes the clipboard. A later `paste_from_selection`
        // on the same chord replaced it and, doing nothing on Windows,
        // swallowed the key.
        .{ .trigger = .{ .key = .{ .physical = .insert }, .mods = .{ .shift = true } }, .action = .{ .paste_from_clipboard = {} } },
        .{ .trigger = .{ .key = .{ .physical = .insert }, .mods = .{ .ctrl = true } }, .action = .{ .copy_to_clipboard = .mixed } },
        // The focus-region cycle left F6 for Ctrl+F6, which gives a bare F6
        // back to htop, Midnight Commander and vim.
        .{ .trigger = .{ .key = .{ .physical = .f6 }, .mods = .{ .ctrl = true } }, .action = .{ .cycle_focus_region = .next } },
        .{ .trigger = .{ .key = .{ .physical = .f6 }, .mods = .{ .ctrl = true, .shift = true } }, .action = .{ .cycle_focus_region = .previous } },
        .{ .trigger = .{ .key = .{ .physical = .f11 } }, .action = .{ .toggle_fullscreen = {} } },
        .{ .trigger = .{ .key = .{ .physical = .enter }, .mods = .{ .ctrl = true, .shift = true } }, .action = .{ .toggle_split_zoom = {} } },
        // Performable: with nothing to undo, redo or step through, the chord
        // goes on to the program in the pane.
        .{ .trigger = .{ .key = .{ .unicode = 'z' }, .mods = .{ .ctrl = true, .shift = true } }, .action = .{ .undo = {} }, .performable = true },
        .{ .trigger = .{ .key = .{ .unicode = 'y' }, .mods = .{ .ctrl = true, .shift = true } }, .action = .{ .redo = {} }, .performable = true },
        .{ .trigger = .{ .key = .{ .physical = .f3 } }, .action = .{ .navigate_search = .previous }, .performable = true },
        .{ .trigger = .{ .key = .{ .physical = .f3 }, .mods = .{ .shift = true } }, .action = .{ .navigate_search = .next }, .performable = true },
    };
    for (cases) |case| {
        errdefer std.debug.print("default binding: {f}\n", .{case.trigger});
        const entry = set.get(case.trigger) orelse return error.DefaultBindingMissing;
        const leaf = switch (entry.value_ptr.*) {
            .leaf => |leaf| leaf,
            else => return error.DefaultBindingNotALeaf,
        };
        try testing.expectEqualDeep(case.action, leaf.action);
        try testing.expectEqual(case.performable, leaf.flags.performable);
    }

    // Left to the program in the pane: a bare F6, Ctrl+Enter, Alt+Enter, and
    // the shell's own Ctrl+Z, Ctrl+Y and Ctrl+R.
    const unbound = [_]Binding.Trigger{
        .{ .key = .{ .physical = .f6 } },
        .{ .key = .{ .physical = .f6 }, .mods = .{ .shift = true } },
        .{ .key = .{ .physical = .enter }, .mods = .{ .ctrl = true } },
        .{ .key = .{ .physical = .enter }, .mods = .{ .alt = true } },
        .{ .key = .{ .unicode = 'z' }, .mods = .{ .ctrl = true } },
        .{ .key = .{ .unicode = 'y' }, .mods = .{ .ctrl = true } },
        .{ .key = .{ .unicode = 'r' }, .mods = .{ .ctrl = true, .shift = true } },
    };
    for (unbound) |trigger| {
        errdefer std.debug.print("bound by default: {f}\n", .{trigger});
        try testing.expect(set.get(trigger) == null);
    }

    // Windows has no selection clipboard, so nothing may default to pasting it.
    var it = set.bindings.iterator();
    while (it.next()) |entry| switch (entry.value_ptr.*) {
        .leaf => |leaf| {
            try testing.expect(leaf.action != .paste_from_selection);
            try testing.expect(leaf.action != .copy_last_command_output);
        },
        else => {},
    };
}

/// See "font-codepoint-map" for documentation.
pub const RepeatableCodepointMap = struct {
    const Self = @This();

    map: FontCodepointMap = .{},

    pub fn parseCLI(self: *Self, alloc: Allocator, input_: ?[]const u8) !void {
        const input = input_ orelse return error.ValueRequired;
        const eql_idx = std.mem.indexOf(u8, input, "=") orelse return error.InvalidValue;
        const whitespace = " \t";
        const key = std.mem.trim(u8, input[0..eql_idx], whitespace);
        const value = std.mem.trim(u8, input[eql_idx + 1 ..], whitespace);
        const valueZ = try alloc.dupeSentinel(u8, value, 0);

        var p: UnicodeRangeParser = .{ .input = key };
        while (try p.next()) |range| {
            try self.map.add(alloc, .{
                .range = range,
                .descriptor = .{
                    .family = valueZ,
                    .monospace = false, // we allow any font
                },
            });
        }
    }

    /// Deep copy of the struct. Required by Config.
    pub fn clone(self: *const Self, alloc: Allocator) Allocator.Error!Self {
        return .{ .map = try self.map.clone(alloc) };
    }

    /// Compare if two of our value are equal. Required by Config.
    pub fn equal(self: Self, other: Self) bool {
        const itemsA = self.map.list.slice();
        const itemsB = other.map.list.slice();
        if (itemsA.len != itemsB.len) return false;
        for (0..itemsA.len) |i| {
            const a = itemsA.get(i);
            const b = itemsB.get(i);
            if (!std.meta.eql(a, b)) return false;
        } else return true;
    }

    /// Used by Formatter
    pub fn formatEntry(
        self: Self,
        formatter: anytype,
    ) !void {
        if (self.map.list.len == 0) {
            try formatter.formatEntry(void, {});
            return;
        }

        var buf: [1024]u8 = undefined;
        const ranges = self.map.list.items(.range);
        const descriptors = self.map.list.items(.descriptor);
        for (ranges, descriptors) |range, descriptor| {
            if (range[0] == range[1]) {
                try formatter.formatEntry(
                    []const u8,
                    std.mem.print(
                        &buf,
                        "U+{X:0>4}={s}",
                        .{
                            range[0],
                            descriptor.family orelse "",
                        },
                    ) catch return error.OutOfMemory,
                );
            } else {
                try formatter.formatEntry(
                    []const u8,
                    std.mem.print(
                        &buf,
                        "U+{X:0>4}-U+{X:0>4}={s}",
                        .{
                            range[0],
                            range[1],
                            descriptor.family orelse "",
                        },
                    ) catch return error.OutOfMemory,
                );
            }
        }
    }

    /// Parses the list of Unicode codepoint ranges. Valid syntax:
    ///
    ///   "" (empty returns null)
    ///   U+1234
    ///   U+1234-5678
    ///   U+1234,U+5678
    ///   U+1234-5678,U+5678
    ///   U+1234,U+5678-U+9ABC
    ///
    /// etc.
    const UnicodeRangeParser = struct {
        input: []const u8,
        i: usize = 0,

        pub fn next(self: *UnicodeRangeParser) !?[2]u21 {
            // Once we're EOF then we're done without an error.
            if (self.eof()) return null;

            // One codepoint no matter what
            const start = try self.parseCodepoint();
            if (self.eof()) return .{ start, start };

            // We're allowed to have any whitespace here
            self.consumeWhitespace();

            // Otherwise we expect either a range or a comma
            switch (self.input[self.i]) {
                // Comma means we have another codepoint but in a different
                // range so we return our current codepoint.
                ',' => {
                    self.advance();
                    self.consumeWhitespace();
                    if (self.eof()) return error.InvalidValue;
                    return .{ start, start };
                },

                // Hyphen means we have a range.
                '-' => {
                    self.advance();
                    self.consumeWhitespace();
                    if (self.eof()) return error.InvalidValue;
                    const end = try self.parseCodepoint();
                    self.consumeWhitespace();
                    if (!self.eof() and self.input[self.i] != ',') return error.InvalidValue;
                    self.advance();
                    self.consumeWhitespace();
                    if (start > end) return error.InvalidValue;
                    return .{ start, end };
                },

                else => return error.InvalidValue,
            }
        }

        fn consumeWhitespace(self: *UnicodeRangeParser) void {
            while (!self.eof()) {
                switch (self.input[self.i]) {
                    ' ', '\t' => self.advance(),
                    else => return,
                }
            }
        }

        fn parseCodepoint(self: *UnicodeRangeParser) !u21 {
            if (self.input[self.i] != 'U') return error.InvalidValue;
            self.advance();
            if (self.eof()) return error.InvalidValue;
            if (self.input[self.i] != '+') return error.InvalidValue;
            self.advance();
            if (self.eof()) return error.InvalidValue;

            const start_i = self.i;
            while (true) {
                const current = self.input[self.i];
                const is_hex = (current >= '0' and current <= '9') or
                    (current >= 'A' and current <= 'F') or
                    (current >= 'a' and current <= 'f');
                if (!is_hex) break;

                // Advance but break on EOF
                self.advance();
                if (self.eof()) break;
            }

            // If we didn't consume a single character, we have an error.
            if (start_i == self.i) return error.InvalidValue;

            return std.fmt.parseInt(u21, self.input[start_i..self.i], 16) catch
                return error.InvalidValue;
        }

        fn advance(self: *UnicodeRangeParser) void {
            self.i += 1;
        }

        fn eof(self: *const UnicodeRangeParser) bool {
            return self.i >= self.input.len;
        }
    };

    test "parseCLI" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var list: Self = .{};
        try list.parseCLI(alloc, "U+ABCD=Comic Sans");
        try list.parseCLI(alloc, "U+0001 - U+0005=Verdana");
        try list.parseCLI(alloc, "U+0006-U+0009, U+ABCD=Courier");

        try testing.expectEqual(@as(usize, 4), list.map.list.len);
        {
            const entry = list.map.list.get(0);
            try testing.expectEqual([2]u21{ 0xABCD, 0xABCD }, entry.range);
            try testing.expectEqualStrings("Comic Sans", entry.descriptor.family.?);
        }
        {
            const entry = list.map.list.get(1);
            try testing.expectEqual([2]u21{ 1, 5 }, entry.range);
            try testing.expectEqualStrings("Verdana", entry.descriptor.family.?);
        }
        {
            const entry = list.map.list.get(2);
            try testing.expectEqual([2]u21{ 6, 9 }, entry.range);
            try testing.expectEqualStrings("Courier", entry.descriptor.family.?);
        }
        {
            const entry = list.map.list.get(3);
            try testing.expectEqual([2]u21{ 0xABCD, 0xABCD }, entry.range);
            try testing.expectEqualStrings("Courier", entry.descriptor.family.?);
        }
    }

    test "formatConfig single" {
        const testing = std.testing;
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();

        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var list: Self = .{};
        try list.parseCLI(alloc, "U+ABCD=Comic Sans");
        try list.formatEntry(formatterpkg.entryFormatter("a", &buf.writer));
        try std.testing.expectEqualSlices(u8, "a = U+ABCD=Comic Sans\n", buf.written());
    }

    test "formatConfig range" {
        const testing = std.testing;
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();

        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var list: Self = .{};
        try list.parseCLI(alloc, "U+0001 - U+0005=Verdana");
        try list.formatEntry(formatterpkg.entryFormatter("a", &buf.writer));
        try std.testing.expectEqualSlices(u8, "a = U+0001-U+0005=Verdana\n", buf.written());
    }

    test "formatConfig multiple" {
        const testing = std.testing;
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();

        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var list: Self = .{};
        try list.parseCLI(alloc, "U+0006-U+0009, U+ABCD=Courier");
        try list.formatEntry(formatterpkg.entryFormatter("a", &buf.writer));
        try std.testing.expectEqualSlices(u8,
            \\a = U+0006-U+0009=Courier
            \\a = U+ABCD=Courier
            \\
        , buf.written());
    }
};

/// See "clipboard-codepoint-map" for documentation.
pub const RepeatableClipboardCodepointMap = struct {
    const Self = @This();

    map: ClipboardCodepointMap = .{},

    pub fn parseCLI(self: *Self, alloc: Allocator, input_: ?[]const u8) !void {
        const input = input_ orelse return error.ValueRequired;
        const eql_idx = std.mem.indexOf(u8, input, "=") orelse return error.InvalidValue;
        const whitespace = " \t";
        const key = std.mem.trim(u8, input[0..eql_idx], whitespace);
        const value = std.mem.trim(u8, input[eql_idx + 1 ..], whitespace);

        // Parse the replacement value - either a codepoint or string
        const replacement: ClipboardCodepointMap.Replacement = if (std.mem.startsWith(u8, value, "U+")) blk: {
            // Parse as codepoint
            const cp_str = value[2..]; // Skip "U+"
            const cp = std.fmt.parseInt(u21, cp_str, 16) catch return error.InvalidValue;
            break :blk .{ .codepoint = cp };
        } else blk: {
            // Parse as UTF-8 string - validate it's valid UTF-8
            if (!std.unicode.utf8ValidateSlice(value)) return error.InvalidValue;
            const value_copy = try alloc.dupe(u8, value);
            break :blk .{ .string = value_copy };
        };

        var p: UnicodeRangeParser = .{ .input = key };
        while (try p.next()) |range| {
            try self.map.add(alloc, .{
                .range = range,
                .replacement = replacement,
            });
        }
    }

    /// Deep copy of the struct. Required by Config.
    pub fn clone(self: *const Self, alloc: Allocator) Allocator.Error!Self {
        return .{ .map = try self.map.clone(alloc) };
    }

    /// Compare if two of our value are equal. Required by Config.
    pub fn equal(self: Self, other: Self) bool {
        const itemsA = self.map.list.slice();
        const itemsB = other.map.list.slice();
        if (itemsA.len != itemsB.len) return false;
        for (0..itemsA.len) |i| {
            const a = itemsA.get(i);
            const b = itemsB.get(i);
            if (!std.meta.eql(a.range, b.range)) return false;
            switch (a.replacement) {
                .codepoint => |cp_a| switch (b.replacement) {
                    .codepoint => |cp_b| if (cp_a != cp_b) return false,
                    .string => return false,
                },
                .string => |str_a| switch (b.replacement) {
                    .string => |str_b| if (!std.mem.eql(u8, str_a, str_b)) return false,
                    .codepoint => return false,
                },
            }
        }
        return true;
    }

    /// Used by Formatter
    pub fn formatEntry(
        self: Self,
        formatter: anytype,
    ) !void {
        if (self.map.list.len == 0) {
            try formatter.formatEntry(void, {});
            return;
        }

        var buf: [1024]u8 = undefined;
        var value_buf: [32]u8 = undefined;
        const ranges = self.map.list.items(.range);
        const replacements = self.map.list.items(.replacement);
        for (ranges, replacements) |range, replacement| {
            const value_str = switch (replacement) {
                .codepoint => |cp| try std.mem.print(&value_buf, "U+{X:0>4}", .{cp}),
                .string => |s| s,
            };

            if (range[0] == range[1]) {
                try formatter.formatEntry(
                    []const u8,
                    std.mem.print(
                        &buf,
                        "U+{X:0>4}={s}",
                        .{ range[0], value_str },
                    ) catch return error.OutOfMemory,
                );
            } else {
                try formatter.formatEntry(
                    []const u8,
                    std.mem.print(
                        &buf,
                        "U+{X:0>4}-U+{X:0>4}={s}",
                        .{ range[0], range[1], value_str },
                    ) catch return error.OutOfMemory,
                );
            }
        }
    }

    /// Reuse the same UnicodeRangeParser from RepeatableCodepointMap
    const UnicodeRangeParser = RepeatableCodepointMap.UnicodeRangeParser;

    test "parseCLI codepoint replacement" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var list: Self = .{};
        try list.parseCLI(alloc, "U+2500=U+002D"); // box drawing → hyphen

        try testing.expectEqual(@as(usize, 1), list.map.list.len);
        const entry = list.map.list.get(0);
        try testing.expectEqual([2]u21{ 0x2500, 0x2500 }, entry.range);
        try testing.expect(entry.replacement == .codepoint);
        try testing.expectEqual(@as(u21, 0x002D), entry.replacement.codepoint);
    }

    test "parseCLI string replacement" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var list: Self = .{};
        try list.parseCLI(alloc, "U+03A3=SUM"); // Greek sigma → "SUM"

        try testing.expectEqual(@as(usize, 1), list.map.list.len);
        const entry = list.map.list.get(0);
        try testing.expectEqual([2]u21{ 0x03A3, 0x03A3 }, entry.range);
        try testing.expect(entry.replacement == .string);
        try testing.expectEqualStrings("SUM", entry.replacement.string);
    }

    test "parseCLI range replacement" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var list: Self = .{};
        try list.parseCLI(alloc, "U+2500-U+2503=|"); // box drawing range → pipe

        try testing.expectEqual(@as(usize, 1), list.map.list.len);
        const entry = list.map.list.get(0);
        try testing.expectEqual([2]u21{ 0x2500, 0x2503 }, entry.range);
        try testing.expect(entry.replacement == .string);
        try testing.expectEqualStrings("|", entry.replacement.string);
    }

    test "formatConfig codepoint" {
        const testing = std.testing;
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();

        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var list: Self = .{};
        try list.parseCLI(alloc, "U+2500=U+002D");
        try list.formatEntry(formatterpkg.entryFormatter("a", &buf.writer));
        try std.testing.expectEqualSlices(u8, "a = U+2500=U+002D\n", buf.written());
    }

    test "formatConfig string" {
        const testing = std.testing;
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();

        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var list: Self = .{};
        try list.parseCLI(alloc, "U+03A3=SUM");
        try list.formatEntry(formatterpkg.entryFormatter("a", &buf.writer));
        try std.testing.expectEqualSlices(u8, "a = U+03A3=SUM\n", buf.written());
    }
};

pub const FontStyle = union(enum) {
    const Self = @This();

    /// Use the default font style that font discovery finds.
    default: void,

    /// Disable this font style completely. This will fall back to using
    /// the regular font when this style is encountered.
    false: void,

    /// A specific named font style to use for this style.
    name: [:0]const u8,

    pub fn parseCLI(self: *Self, alloc: Allocator, input: ?[]const u8) !void {
        const value = input orelse return error.ValueRequired;

        if (std.mem.eql(u8, value, "default")) {
            self.* = .{ .default = {} };
            return;
        }

        if (std.mem.eql(u8, value, "false")) {
            self.* = .{ .false = {} };
            return;
        }

        const nameZ = try alloc.dupeSentinel(u8, value, 0);
        self.* = .{ .name = nameZ };
    }

    /// Returns the string name value that can be used with a font
    /// descriptor.
    pub fn nameValue(self: Self) ?[:0]const u8 {
        return switch (self) {
            .default, .false => null,
            .name => self.name,
        };
    }

    /// Deep copy of the struct. Required by Config.
    pub fn clone(self: Self, alloc: Allocator) Allocator.Error!Self {
        return switch (self) {
            .default, .false => self,
            .name => |v| .{ .name = try alloc.dupeSentinel(u8, v, 0) },
        };
    }

    /// Used by Formatter
    pub fn formatEntry(self: Self, formatter: formatterpkg.EntryFormatter) !void {
        switch (self) {
            .default, .false => try formatter.formatEntry(
                []const u8,
                @tagName(self),
            ),

            .name => |name| {
                try formatter.formatEntry([:0]const u8, name);
            },
        }
    }

    test "parseCLI" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var p: Self = .{ .default = {} };
        try p.parseCLI(alloc, "default");
        try testing.expectEqual(Self{ .default = {} }, p);

        try p.parseCLI(alloc, "false");
        try testing.expectEqual(Self{ .false = {} }, p);

        try p.parseCLI(alloc, "bold");
        try testing.expectEqualStrings("bold", p.name);
    }

    test "formatConfig default" {
        const testing = std.testing;
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();

        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var p: Self = .{ .default = {} };
        try p.parseCLI(alloc, "default");
        try p.formatEntry(formatterpkg.entryFormatter("a", &buf.writer));
        try std.testing.expectEqualSlices(u8, "a = default\n", buf.written());
    }

    test "formatConfig false" {
        const testing = std.testing;
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();

        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var p: Self = .{ .default = {} };
        try p.parseCLI(alloc, "false");
        try p.formatEntry(formatterpkg.entryFormatter("a", &buf.writer));
        try std.testing.expectEqualSlices(u8, "a = false\n", buf.written());
    }

    test "formatConfig named" {
        const testing = std.testing;
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();

        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var p: Self = .{ .default = {} };
        try p.parseCLI(alloc, "bold");
        try p.formatEntry(formatterpkg.entryFormatter("a", &buf.writer));
        try std.testing.expectEqualSlices(u8, "a = bold\n", buf.written());
    }
};

/// See `font-synthetic-style` for documentation.
pub const FontSyntheticStyle = @import("font_types.zig").FontSyntheticStyle;

/// See "font-shaping-break" for documentation
pub const FontShapingBreak = packed struct {
    cursor: bool = true,
};

/// File values are literal. Keep the usual quotes unless they would
/// overflow a line that the reader accepted without them.
fn writeRegexEntry(formatter: formatterpkg.EntryFormatter, pattern: []const u8) !void {
    const max = cli_args.LineIterator.max_line_len;
    if (std.mem.indexOfScalar(u8, pattern, '\n') != null) return error.InvalidRegexLine;
    const compact = formatter.name.len + 1 + pattern.len;
    if (compact + 2 <= max) {
        const sep: []const u8 = if (compact + 4 <= max) " = " else "=";
        return formatter.writer.print("{s}{s}\"{s}\"\n", .{ formatter.name, sep, pattern });
    }
    // An outer quote pair or edge whitespace would be stripped on reload.
    if (compact > max or std.mem.trim(u8, pattern, cli_args.whitespace ++ "\r").len != pattern.len or
        (pattern.len >= 2 and pattern[0] == '"' and pattern[pattern.len - 1] == '"'))
        return error.InvalidRegexLine;
    try formatter.writer.print("{s}={s}\n", .{ formatter.name, pattern });
}

/// See "link" for documentation.
pub const RepeatableLink = struct {
    const Self = @This();

    links: std.ArrayList(inputpkg.Link) = .empty,

    pub fn parseCLI(self: *Self, alloc: Allocator, input_: ?[]const u8) !void {
        const regex = try parseOptionalRegexEntry(alloc, input_) orelse {
            // The built-in URL matcher is appended later during surface
            // derived-config construction.
            self.links.clearRetainingCapacity();
            return;
        };
        errdefer alloc.free(regex);
        try self.links.append(alloc, .{
            .regex = regex,
            .action = .{ .open = {} },
            .highlight = .{ .hover_mods = inputpkg.ctrlOrSuper(.{}) },
        });
    }

    /// Deep copy of the struct. Required by Config.
    pub fn clone(
        self: *const Self,
        alloc: Allocator,
    ) Allocator.Error!Self {
        // Note: we don't do any errdefers below since the allocation
        // is expected to be arena allocated.

        var list = try std.ArrayListUnmanaged(inputpkg.Link).initCapacity(
            alloc,
            self.links.items.len,
        );
        for (self.links.items) |item| {
            const copy = try item.clone(alloc);
            list.appendAssumeCapacity(copy);
        }

        return .{ .links = list };
    }

    /// Compare if two of our value are requal. Required by Config.
    pub fn equal(self: Self, other: Self) bool {
        const itemsA = self.links.items;
        const itemsB = other.links.items;
        if (itemsA.len != itemsB.len) return false;
        for (itemsA, itemsB) |*a, *b| {
            if (!a.equal(b)) return false;
        } else return true;
    }

    /// Used by Formatter
    pub fn formatEntry(self: Self, formatter: formatterpkg.EntryFormatter) !void {
        if (self.links.items.len == 0) {
            try formatter.formatEntry(void, {});
            return;
        }

        for (self.links.items) |item| try writeRegexEntry(formatter, item.regex);
    }

    test "RepeatableLink parseCLI bare regex uses system opener defaults" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var links: Self = .{};
        try links.parseCLI(alloc, "^foo://bar$");

        try testing.expectEqual(@as(usize, 1), links.links.items.len);
        try testing.expectEqualStrings("^foo://bar$", links.links.items[0].regex);
        try testing.expectEqual(inputpkg.Link.Action{ .open = {} }, links.links.items[0].action);
        try testing.expectEqualDeep(
            inputpkg.Link.Highlight{ .hover_mods = inputpkg.ctrlOrSuper(.{}) },
            links.links.items[0].highlight,
        );

        try links.parseCLI(alloc, "");
        try testing.expectEqual(@as(usize, 0), links.links.items.len);
    }

    test "RepeatableLink parseCLI missing value returns ValueRequired" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();

        var links: Self = .{};
        try testing.expectError(error.ValueRequired, links.parseCLI(arena.allocator(), null));
    }

    test "RepeatableLink formatEntry quotes regex values" {
        const testing = std.testing;
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();

        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var links: Self = .{};
        try links.parseCLI(alloc, "^foo,bar$");
        try links.formatEntry(formatterpkg.entryFormatter("link", &buf.writer));
        try testing.expectEqualSlices(u8, "link = \"^foo,bar$\"\n", buf.written());
    }

    test "RepeatableLink formatEntry respects the config line limit for long CLI regex values" {
        const testing = std.testing;
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();

        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        const max = cli_args.LineIterator.max_line_len;
        const input = try alloc.alloc(u8, 5000);
        @memset(input, 'a');
        const regex = input[0 .. max - "link = \"\"".len];

        var links: Self = .{};
        try links.parseCLI(alloc, regex);
        try links.formatEntry(formatterpkg.entryFormatter("link", &buf.writer));

        const expected = try std.fmt.allocPrint(alloc, "link = \"{s}\"\n", .{regex});
        try testing.expectEqualStrings(expected, buf.written());

        // Even with no padding or quotes, the next byte cannot be read back.
        for ([_]usize{ max - "link=".len + 1, input.len }) |len| {
            var too_long: Self = .{};
            try too_long.parseCLI(alloc, input[0..len]);
            try testing.expectError(error.InvalidRegexLine, too_long.formatEntry(formatterpkg.entryFormatter("link", &buf.writer)));
            try testing.expectEqualStrings(expected, buf.written());
        }
    }
};

/// Copy a regex list entry as it is written. A null result clears the caller's
/// list.
fn parseOptionalRegexEntry(alloc: Allocator, input_: ?[]const u8) !?[]const u8 {
    const input = input_ orelse return error.ValueRequired;
    if (input.len == 0) return null;
    return try alloc.dupe(u8, input);
}

/// See `quick-select-patterns` for documentation.
pub const QuickSelectPatterns = struct {
    const Self = @This();

    list: std.ArrayListUnmanaged([]const u8) = .empty,

    pub fn parseCLI(self: *Self, alloc: Allocator, input_: ?[]const u8) !void {
        const regex = try parseOptionalRegexEntry(alloc, input_) orelse {
            self.list.clearRetainingCapacity();
            return;
        };
        errdefer alloc.free(regex);
        try self.list.append(alloc, regex);
    }

    pub fn clone(self: *const Self, alloc: Allocator) Allocator.Error!Self {
        var list = try std.ArrayListUnmanaged([]const u8).initCapacity(alloc, self.list.items.len);
        errdefer {
            for (list.items) |item| alloc.free(item);
            list.deinit(alloc);
        }
        for (self.list.items) |item| list.appendAssumeCapacity(try alloc.dupe(u8, item));
        return .{ .list = list };
    }

    pub fn equal(self: Self, other: Self) bool {
        if (self.list.items.len != other.list.items.len) return false;
        for (self.list.items, other.list.items) |lhs, rhs| {
            if (!std.mem.eql(u8, lhs, rhs)) return false;
        } else return true;
    }

    pub fn formatEntry(self: Self, formatter: formatterpkg.EntryFormatter) !void {
        if (self.list.items.len == 0) {
            try formatter.formatEntry(void, {});
            return;
        }
        for (self.list.items) |item| try writeRegexEntry(formatter, item);
    }

    test "hints: quick select patterns add and clear values" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        var patterns: Self = .{};

        try patterns.parseCLI(alloc, "^foo://bar$");
        try patterns.parseCLI(alloc, "^C:\\\\work$");
        try testing.expectEqual(@as(usize, 2), patterns.list.items.len);
        try testing.expectEqualStrings("^foo://bar$", patterns.list.items[0]);
        try testing.expectEqualStrings("^C:\\\\work$", patterns.list.items[1]);

        try patterns.parseCLI(alloc, "");
        try testing.expectEqual(@as(usize, 0), patterns.list.items.len);
    }
};

/// See `quick-select-alphabet` for documentation.
pub const QuickSelectAlphabet = struct {
    const Self = @This();

    /// Home-row characters used to generate quick-select labels when the
    /// user has not configured their own alphabet.
    pub const default = "asdfghjkl";

    pub const Error = error{
        EmptyAlphabet,
        AlphabetTooShort,
        DuplicateCharacter,
        CaseCollidingCharacter,
        NonAsciiCharacter,
    };

    /// A usable alphabet has at least two characters and every character is a
    /// distinct printable ASCII byte, so a typed label maps to exactly one
    /// target.
    ///
    /// Two is the real floor, not one: labels are prefix-free, so a
    /// single-character alphabet can only ever name one target. Accepting it
    /// here would push the failure to the first viewport with two matches,
    /// where the overlay would just silently refuse to open.
    pub fn validate(alphabet: []const u8) Error!void {
        if (alphabet.len == 0) return error.EmptyAlphabet;
        if (alphabet.len == 1) return error.AlphabetTooShort;
        var seen: [128]bool = @splat(false);
        for (alphabet) |char| {
            if (char < 0x20 or char >= 0x7f) return error.NonAsciiCharacter;
            if (seen[char]) return error.DuplicateCharacter;
            if (std.ascii.isAlphabetic(char)) {
                const folded = std.ascii.toLower(char);
                if (seen[folded] or seen[std.ascii.toUpper(char)]) {
                    return error.CaseCollidingCharacter;
                }
            }
            seen[char] = true;
        }
    }

    value: [:0]const u8 = Self.default,

    pub fn parseCLI(self: *Self, alloc: Allocator, input_: ?[]const u8) !void {
        const alphabet = input_ orelse return error.ValueRequired;
        validate(alphabet) catch return error.InvalidValue;
        self.value = try alloc.dupeSentinel(u8, alphabet, 0);
    }

    pub fn clone(self: *const Self, alloc: Allocator) Allocator.Error!Self {
        return .{ .value = try alloc.dupeSentinel(u8, self.value, 0) };
    }

    pub fn equal(self: Self, other: Self) bool {
        return std.mem.eql(u8, self.value, other.value);
    }

    pub fn formatEntry(self: Self, formatter: formatterpkg.EntryFormatter) !void {
        // The config reader takes this pair of quotes off again.
        try formatter.writer.print("{s} = \"{s}\"\n", .{ formatter.name, self.value });
    }

    test "hints: quick select alphabet validates non-empty unique ASCII" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        var alphabet: Self = .{};
        try alphabet.parseCLI(arena.allocator(), "arst");
        try testing.expectEqualStrings("arst", alphabet.value);
        try testing.expectError(error.InvalidValue, alphabet.parseCLI(arena.allocator(), ""));
        // One character cannot label two targets, so it is rejected up front
        // rather than failing later when the overlay tries to open.
        try testing.expectError(error.InvalidValue, alphabet.parseCLI(arena.allocator(), "a"));
        try testing.expectError(error.AlphabetTooShort, validate("a"));
        try testing.expectError(error.InvalidValue, alphabet.parseCLI(arena.allocator(), "aa"));
        try testing.expectError(error.InvalidValue, alphabet.parseCLI(arena.allocator(), "aA"));
        try testing.expectError(error.CaseCollidingCharacter, validate("aA"));
        try testing.expectError(error.InvalidValue, alphabet.parseCLI(arena.allocator(), "a\xC3\xA9"));
        try alphabet.parseCLI(arena.allocator(), "ab ");
        try testing.expectEqualStrings("ab ", alphabet.value);
    }
};

/// Options for copy on select behavior.
pub const CopyOnSelect = enum {
    /// Disables copy on select entirely. This is the default on macOS.
    none,

    /// Copy on select is enabled, but goes to the selection clipboard.
    /// This is not supported on platforms such as macOS. This is the default
    /// on Linux.
    primary,

    /// Copy on select is enabled and goes to the system clipboard.
    clipboard,

    /// Copy on select is enabled and goes to both the system clipboard
    /// and the selection clipboard (for Linux).
    both,
};

/// Options for right-click actions.
pub const RightClickAction = enum {
    /// No action is taken on right-click.
    ignore,

    /// Pastes from the system clipboard.
    paste,

    /// Copies the selected text to the system clipboard.
    copy,

    /// Copies the selected text to the system clipboard and
    /// pastes the clipboard if no text is selected.
    @"copy-or-paste",

    /// Shows a context menu with options.
    @"context-menu",
};

/// Options for middle-click actions.
pub const MiddleClickAction = enum {
    /// Paste from the selection clipboard.
    @"primary-paste",
    /// Paste from the standard clipboard.
    @"clipboard-paste",

    /// No action is taken on middle click.
    ignore,
};

/// Shell integration values
pub const ShellIntegration = enum {
    none,
    detect,
    bash,
    elvish,
    fish,
    nushell,
    zsh,
};

/// See utf8-console.
pub const Utf8Console = windows_shell.Utf8Console;

/// See editor-command.
pub const EditorCommand = @import("editor_command.zig").EditorCommand;

/// See `visual-studio-profiles`.
pub const VisualStudioProfiles = windows_shell.VisualStudioProfiles;

/// Shell integration features
pub const ShellIntegrationFeatures = packed struct {
    cursor: bool = true,
    sudo: bool = false,
    title: bool = true,
    @"ssh-env": bool = false,
    @"ssh-terminfo": bool = false,
    path: bool = true,
};

/// See vt-xt-checksum-extension
pub const XtChecksumExtension = packed struct {
    negate: bool = true,
    attributes: bool = true,
    trim: bool = true,
    undrawn: bool = false,
    full: bool = false,
};

pub const SplitPreserveZoom = packed struct {
    navigation: bool = false,
};

pub const RepeatableCommand = struct {
    const Self = @This();

    value: std.ArrayListUnmanaged(inputpkg.Command) = .empty,
    value_c: std.ArrayListUnmanaged(inputpkg.Command.C) = .empty,

    /// ghostty_config_command_list_s
    pub const C = extern struct {
        commands: [*]inputpkg.Command.C,
        len: usize,
    };

    pub fn cval(self: *const Self) C {
        return .{
            .commands = self.value_c.items.ptr,
            .len = self.value_c.items.len,
        };
    }

    pub fn init(self: *Self, alloc: Allocator) !void {
        self.value = .empty;
        self.value_c = .empty;
        errdefer {
            self.value.deinit(alloc);
            self.value_c.deinit(alloc);
        }
        try self.value.ensureUnusedCapacity(alloc, inputpkg.command.defaults.len);
        try self.value_c.ensureUnusedCapacity(alloc, inputpkg.command.defaults.len);
        for (inputpkg.command.defaults) |cmd| {
            // Upstream translates these for its GTK runtime only. The fork
            // ships only the Win32 runtime, so the entries stay as written.
            self.value.appendAssumeCapacity(cmd);
            self.value_c.appendAssumeCapacity(try cmd.cval(alloc));
        }
    }

    pub fn parseCLI(
        self: *Self,
        alloc: Allocator,
        input_: ?[]const u8,
    ) !void {
        // Unset or empty input restores the default entries
        const input = input_ orelse "";
        if (input.len == 0) {
            log.info("config has 'command-palette-entry =', using default entries", .{});
            try self.init(alloc);
            return;
        }

        if (std.mem.eql(u8, input, "clear")) {
            log.info("config has 'command-palette-entry = clear', all command entries cleared", .{});
            self.value.clearRetainingCapacity();
            self.value_c.clearRetainingCapacity();
            return;
        }

        // Reserve space in our lists
        try self.value.ensureUnusedCapacity(alloc, 1);
        try self.value_c.ensureUnusedCapacity(alloc, 1);

        const cmd = try cli.args.parseAutoStruct(
            inputpkg.Command,
            alloc,
            input,
            null,
        );
        const cmd_c = try cmd.cval(alloc);
        self.value.appendAssumeCapacity(cmd);
        self.value_c.appendAssumeCapacity(cmd_c);
    }

    /// Deep copy of the struct. Required by Config.
    pub fn clone(self: *const Self, alloc: Allocator) Allocator.Error!Self {
        const value = try self.value.clone(alloc);
        for (value.items) |*item| {
            item.* = try item.clone(alloc);
        }

        // Cloning value_c directly would copy Command.C structs
        // whose string pointers still reference the source config's
        // memory — the clone must stay valid after the source is
        // freed.
        var value_c: std.ArrayListUnmanaged(inputpkg.Command.C) = .empty;
        try value_c.ensureTotalCapacityPrecise(alloc, value.items.len);
        for (value.items) |item| {
            value_c.appendAssumeCapacity(try item.cval(alloc));
        }

        return .{
            .value = value,
            .value_c = value_c,
        };
    }

    test "RepeatableCommand clone owns C command strings" {
        const testing = std.testing;
        var copy_arena = std.heap.ArenaAllocator.init(testing.allocator);
        defer copy_arena.deinit();
        const copy = copy: {
            var source_arena = std.heap.ArenaAllocator.init(testing.allocator);
            defer source_arena.deinit();
            var source: Self = .{};
            try source.parseCLI(source_arena.allocator(), "title:Custom,description:Description,action:text:payload");
            const result = try source.clone(copy_arena.allocator());
            const original_c = source.value_c.items[0];
            const copied_c = result.value_c.items[0];
            // Check ownership before releasing the source, so the regression
            // fails without reading freed memory on the broken clone.
            try testing.expect(copied_c.action != original_c.action);
            try testing.expect(copied_c.title == result.value.items[0].title.ptr);
            try testing.expect(copied_c.description == result.value.items[0].description.ptr);
            break :copy result;
        };
        const command_c = copy.cval().commands[0];
        try testing.expectEqualStrings("text:payload", std.mem.span(command_c.action));
        try testing.expectEqualStrings("Custom", std.mem.span(command_c.title));
        try testing.expectEqualStrings("Description", std.mem.span(command_c.description));
        try testing.expectEqualStrings("text", std.mem.span(command_c.action_key));
    }

    /// Compare if two of our value are equal. Required by Config.
    pub fn equal(self: RepeatableCommand, other: RepeatableCommand) bool {
        if (self.value.items.len != other.value.items.len) return false;
        for (self.value.items, other.value.items) |a, b| {
            if (!a.equal(b)) return false;
        }

        return true;
    }

    /// Used by Formatter
    pub fn formatEntry(
        self: RepeatableCommand,
        formatter: formatterpkg.EntryFormatter,
    ) !void {
        if (self.value.items.len == 0) {
            try formatter.formatEntry(void, {});
            return;
        }

        for (self.value.items) |item| {
            var buf: [4096]u8 = undefined;
            var writer: std.Io.Writer = .fixed(&buf);

            writer.print(
                "title:\"{f}\"",
                .{std.zig.fmtString(item.title)},
            ) catch return error.OutOfMemory;

            if (item.description.len > 0) {
                writer.print(
                    ",description:\"{f}\"",
                    .{std.zig.fmtString(item.description)},
                ) catch return error.OutOfMemory;
            }

            // Action.format writes string parameters as they are; quoted,
            // they need the Zig escapes parseAutoStruct decodes, as the
            // title and description get.
            var action_buf: [4096]u8 = undefined;
            var action: std.Io.Writer = .fixed(&action_buf);
            action.print("{f}", .{item.action}) catch return error.OutOfMemory;
            writer.print(
                ",action:\"{f}\"",
                .{std.zig.fmtString(action.buffered())},
            ) catch return error.OutOfMemory;

            try formatter.formatEntry([]const u8, writer.buffered());
        }
    }

    test "RepeatableCommand parseCLI" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var list: RepeatableCommand = .{};
        try list.parseCLI(alloc, "title:Foo,action:ignore");
        try list.parseCLI(alloc, "title:Bar,description:bobr,action:text:ale bydle");
        try list.parseCLI(alloc, "title:Quux,description:boo,action:increase_font_size:2.5");
        try list.parseCLI(alloc, "title:Baz,description:Raspberry Pie,action:set_font_size:3.14");

        try testing.expectEqual(@as(usize, 4), list.value.items.len);

        try testing.expectEqual(inputpkg.Binding.Action.ignore, list.value.items[0].action);
        try testing.expectEqualStrings("Foo", list.value.items[0].title);

        try testing.expect(list.value.items[1].action == .text);
        try testing.expectEqualStrings("ale bydle", list.value.items[1].action.text);
        try testing.expectEqualStrings("Bar", list.value.items[1].title);
        try testing.expectEqualStrings("bobr", list.value.items[1].description);

        try testing.expectEqual(
            inputpkg.Binding.Action{ .increase_font_size = 2.5 },
            list.value.items[2].action,
        );
        try testing.expectEqualStrings("Quux", list.value.items[2].title);
        try testing.expectEqualStrings("boo", list.value.items[2].description);

        try testing.expectEqual(
            inputpkg.Binding.Action{ .set_font_size = 3.14 },
            list.value.items[3].action,
        );
        try testing.expectEqualStrings("Baz", list.value.items[3].title);
        try testing.expectEqualStrings("Raspberry Pie", list.value.items[3].description);

        try list.parseCLI(alloc, "clear");
        try testing.expectEqual(@as(usize, 0), list.value.items.len);

        try list.parseCLI(alloc, "");
        try testing.expectEqual(inputpkg.command.defaults.len, list.value.items.len);
    }

    test "RepeatableCommand parseCLI: an action without its parameter takes the parameter's default (QR-44)" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        // A 1.3 palette entry: `open_config` had no parameter before 1.4.
        // `new_split` is another tagged union with a declared default.
        var list: RepeatableCommand = .{};
        try list.parseCLI(alloc, "title:Open Config,action:open_config");
        try list.parseCLI(alloc, "title:Split,action:new_split");
        try list.parseCLI(alloc, "title:Split Left,action:new_split:left");
        try testing.expectEqual(@as(usize, 3), list.value.items.len);
        try testing.expectEqual(inputpkg.Binding.Action{ .open_config = .os_open }, list.value.items[0].action);
        try testing.expectEqual(inputpkg.Binding.Action{ .new_split = .auto }, list.value.items[1].action);
        try testing.expectEqual(inputpkg.Binding.Action{ .new_split = .left }, list.value.items[2].action);
        // A colon with nothing after it still names no value.
        try testing.expectError(error.InvalidValue, list.parseCLI(alloc, "title:Bad,action:open_config:"));
    }

    test "RepeatableCommand clone rebuilds the C mirror" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var list: RepeatableCommand = .{};
        try list.parseCLI(alloc, "title:Foo,description:bar,action:new_tab");

        const copy = try list.clone(alloc);
        try testing.expectEqual(list.value_c.items.len, copy.value_c.items.len);
        // The clone's C strings must not alias the source's — the
        // source config can be freed while the clone lives on.
        try testing.expect(list.value_c.items[0].title != copy.value_c.items[0].title);
        try testing.expectEqualStrings(
            std.mem.span(list.value_c.items[0].title),
            std.mem.span(copy.value_c.items[0].title),
        );
    }

    test "RepeatableCommand formatConfig empty" {
        const testing = std.testing;
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();

        var list: RepeatableCommand = .{};
        try list.formatEntry(formatterpkg.entryFormatter("a", &buf.writer));
        try std.testing.expectEqualSlices(u8, "a = \n", buf.written());
    }

    test "RepeatableCommand formatConfig single item" {
        const testing = std.testing;
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();

        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var list: RepeatableCommand = .{};
        try list.parseCLI(alloc, "title:Bobr, action:text:Bober");
        try list.formatEntry(formatterpkg.entryFormatter("a", &buf.writer));
        try std.testing.expectEqualSlices(u8, "a = title:\"Bobr\",action:\"text:Bober\"\n", buf.written());
    }

    test "RepeatableCommand formatConfig multiple items" {
        const testing = std.testing;
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();

        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var list: RepeatableCommand = .{};
        try list.parseCLI(alloc, "title:Bobr, action:text:kurwa");
        try list.parseCLI(alloc, "title:Ja,   description: pierdole,  action:text:jakie bydle");
        try list.formatEntry(formatterpkg.entryFormatter("a", &buf.writer));
        try std.testing.expectEqualSlices(u8, "a = title:\"Bobr\",action:\"text:kurwa\"\na = title:\"Ja\",description:\"pierdole\",action:\"text:jakie bydle\"\n", buf.written());
    }

    test "RepeatableCommand formatConfig escapes a quoted action's string parameter" {
        const testing = std.testing;
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();

        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var list: RepeatableCommand = .{};
        try list.parseCLI(alloc, "title:Bobr,action:\"text:\\\"hi\\\" \\\\x15\"");
        try testing.expectEqualStrings("\"hi\" \\x15", list.value.items[0].action.text);
        try list.formatEntry(formatterpkg.entryFormatter("a", &buf.writer));
        try testing.expectEqualStrings("a = title:\"Bobr\",action:\"text:\\\"hi\\\" \\\\x15\"\n", buf.written());

        var parsed: RepeatableCommand = .{};
        try parsed.parseCLI(alloc, buf.written()["a = ".len .. buf.written().len - 1]);
        try testing.expect(list.equal(parsed));
    }

    test "RepeatableCommand parseCLI commas" {
        const testing = std.testing;

        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        {
            var list: RepeatableCommand = .{};
            try list.parseCLI(alloc, "title:\"Bo,br\",action:\"text:kur,wa\"");
            try testing.expectEqual(@as(usize, 1), list.value.items.len);

            const item = list.value.items[0];
            try testing.expectEqualStrings("Bo,br", item.title);
            try testing.expectEqualStrings("", item.description);
            try testing.expect(item.action == .text);
            try testing.expectEqualStrings("kur,wa", item.action.text);
        }
        {
            var list: RepeatableCommand = .{};
            try list.parseCLI(alloc, "title:\"Bo,br\",description:\"abc,def\",action:text:kurwa");
            try testing.expectEqual(@as(usize, 1), list.value.items.len);

            const item = list.value.items[0];
            try testing.expectEqualStrings("Bo,br", item.title);
            try testing.expectEqualStrings("abc,def", item.description);
            try testing.expect(item.action == .text);
            try testing.expectEqualStrings("kurwa", item.action.text);
        }
    }

    test "RepeatableCommand cval" {
        const testing = std.testing;

        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var list: RepeatableCommand = .{};
        try list.parseCLI(alloc, "title:Foo,action:ignore");
        try list.parseCLI(alloc, "title:Bar,description:bobr,action:text:ale bydle");

        try testing.expectEqual(@as(usize, 2), list.value.items.len);
        try testing.expectEqual(@as(usize, 2), list.value_c.items.len);

        const cv = list.cval();
        try testing.expectEqual(@as(usize, 2), cv.len);

        // First entry
        try testing.expectEqualStrings("Foo", std.mem.sliceTo(cv.commands[0].title, 0));
        try testing.expectEqualStrings("ignore", std.mem.sliceTo(cv.commands[0].action_key, 0));
        try testing.expectEqualStrings("ignore", std.mem.sliceTo(cv.commands[0].action, 0));

        // Second entry
        try testing.expectEqualStrings("Bar", std.mem.sliceTo(cv.commands[1].title, 0));
        try testing.expectEqualStrings("bobr", std.mem.sliceTo(cv.commands[1].description, 0));
        try testing.expectEqualStrings("text", std.mem.sliceTo(cv.commands[1].action_key, 0));
        try testing.expectEqualStrings("text:ale bydle", std.mem.sliceTo(cv.commands[1].action, 0));
    }

    test "RepeatableCommand cval cleared" {
        const testing = std.testing;

        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        var list: RepeatableCommand = .{};
        try list.parseCLI(alloc, "title:Foo,action:ignore");
        try testing.expectEqual(@as(usize, 1), list.cval().len);

        try list.parseCLI(alloc, "clear");
        try testing.expectEqual(@as(usize, 0), list.cval().len);
    }
};

/// OSC 4, 10, 11, and 12 default color reporting format.
pub const OSCColorReportFormat = enum {
    none,
    @"8-bit",
    @"16-bit",
};

/// The default window theme.
pub const WindowTheme = enum {
    auto,
    system,
    light,
    dark,
    ghostty,
};

/// See window-colorspace
pub const WindowColorspace = enum {
    srgb,
    @"display-p3",
};

/// See single-instance
pub const GtkSingleInstance = enum {
    false,
    true,
    detect,

    pub const default: GtkSingleInstance = .detect;
};

/// See gtk-tabs-location
pub const GtkTabsLocation = enum {
    top,
    bottom,
};

/// See gtk-toolbar-style
pub const GtkToolbarStyle = enum {
    flat,
    raised,
    @"raised-border",
};

/// See gtk-titlebar-style
pub const GtkTitlebarStyle = enum(c_int) {
    native,
    tabs,

    pub const getGObjectType = switch (build_config.app_runtime) {
        .none, .win32 => void,
    };
};

/// See app-notifications
pub const AppNotifications = packed struct {
    @"clipboard-copy": bool = true,
    @"config-reload": bool = true,
};

/// See bell-features
pub const BellFeatures = packed struct {
    system: bool = false,
    audio: bool = false,
    attention: bool = true,
    title: bool = true,
    border: bool = false,
};

/// See mouse-shift-capture
pub const MouseShiftCapture = enum {
    false,
    true,
    always,
    never,
};

/// See mouse-scroll-multiplier
pub const MouseScrollMultiplier = struct {
    const Self = @This();

    precision: f64 = 1,
    discrete: f64 = 3,

    pub const default: MouseScrollMultiplier = .{};

    pub fn parseCLI(self: *Self, alloc: Allocator, input_: ?[]const u8) !void {
        const input = input_ orelse return error.ValueRequired;
        self.* = cli.args.parseAutoStruct(
            MouseScrollMultiplier,
            alloc,
            input,
            self.*,
        ) catch |err| switch (err) {
            error.InvalidValue => bare: {
                const v = std.fmt.parseFloat(
                    f64,
                    input,
                ) catch return error.InvalidValue;
                break :bare .{
                    .precision = v,
                    .discrete = v,
                };
            },
            else => return err,
        };
    }

    /// Deep copy of the struct. Required by Config.
    pub fn clone(self: *const Self, alloc: Allocator) Allocator.Error!Self {
        _ = alloc;
        return self.*;
    }

    /// Compare if two of our value are equal. Required by Config.
    pub fn equal(self: Self, other: Self) bool {
        return self.precision == other.precision and self.discrete == other.discrete;
    }

    /// Used by Formatter
    pub fn formatEntry(self: Self, formatter: formatterpkg.EntryFormatter) !void {
        var buf: [4096]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        writer.print(
            "precision:{d},discrete:{d}",
            .{ self.precision, self.discrete },
        ) catch return error.OutOfMemory;
        try formatter.formatEntry([]const u8, writer.buffered());
    }

    test "parse" {
        const testing = std.testing;
        const alloc = testing.allocator;
        const epsilon = 0.00001;

        var args: Self = .{ .precision = 0.1, .discrete = 3 };
        try args.parseCLI(alloc, "3");
        try testing.expectApproxEqAbs(3, args.precision, epsilon);
        try testing.expectApproxEqAbs(3, args.discrete, epsilon);

        args = .{ .precision = 0.1, .discrete = 3 };
        try args.parseCLI(alloc, "precision:1");
        try testing.expectApproxEqAbs(1, args.precision, epsilon);
        try testing.expectApproxEqAbs(3, args.discrete, epsilon);

        args = .{ .precision = 0.1, .discrete = 3 };
        try args.parseCLI(alloc, "discrete:5");
        try testing.expectApproxEqAbs(0.1, args.precision, epsilon);
        try testing.expectApproxEqAbs(5, args.discrete, epsilon);

        args = .{ .precision = 0.1, .discrete = 3 };
        try args.parseCLI(alloc, "precision:3,discrete:7");
        try testing.expectApproxEqAbs(3, args.precision, epsilon);
        try testing.expectApproxEqAbs(7, args.discrete, epsilon);

        args = .{ .precision = 0.1, .discrete = 3 };
        try args.parseCLI(alloc, "discrete:8,precision:6");
        try testing.expectApproxEqAbs(6, args.precision, epsilon);
        try testing.expectApproxEqAbs(8, args.discrete, epsilon);

        args = .default;
        try testing.expectError(error.InvalidValue, args.parseCLI(alloc, "foo:1"));
        try testing.expectError(error.InvalidValue, args.parseCLI(alloc, "precision:bar"));
        try testing.expectError(error.InvalidValue, args.parseCLI(alloc, "precision:1,discrete:3,foo:5"));
        try testing.expectError(error.InvalidValue, args.parseCLI(alloc, "precision:1,,discrete:3"));
        try testing.expectError(error.InvalidValue, args.parseCLI(alloc, ",precision:1,discrete:3"));
    }

    test "format entry MouseScrollMultiplier" {
        const testing = std.testing;
        var buf: std.Io.Writer.Allocating = .init(testing.allocator);
        defer buf.deinit();

        var args: Self = .{ .precision = 1.5, .discrete = 2.5 };
        try args.formatEntry(formatterpkg.entryFormatter("mouse-scroll-multiplier", &buf.writer));
        try testing.expectEqualSlices(u8, "mouse-scroll-multiplier = precision:1.5,discrete:2.5\n", buf.written());
    }
};

/// How to treat requests to write to or read from the clipboard
pub const ClipboardAccess = enum {
    allow,
    deny,
    ask,
};

/// See window-save-state
pub const WindowSaveState = enum {
    default,
    never,
    always,
};

/// See window-new-tab-position
pub const WindowNewTabPosition = enum {
    current,
    end,
};

/// See window-show-tab-bar
pub const WindowShowTabBar = enum {
    always,
    auto,
    never,
};

/// See drag-handle
pub const DragHandle = enum {
    always,
    auto,
    never,
};

/// See resize-overlay
pub const ResizeOverlay = enum {
    always,
    never,
    @"after-first",
};

/// See resize-overlay-position
pub const ResizeOverlayPosition = enum {
    center,
    @"top-left",
    @"top-center",
    @"top-right",
    @"bottom-left",
    @"bottom-center",
    @"bottom-right",
};

/// See quick-terminal-position
pub const QuickTerminalPosition = enum {
    top,
    bottom,
    left,
    right,
    center,
};

/// See quick-terminal-layer
pub const QuickTerminalLayer = enum {
    overlay,
    top,
    bottom,
    background,
};

/// See quick-terminal-size
pub const QuickTerminalSize = struct {
    primary: ?Size = null,
    secondary: ?Size = null,

    pub const Size = union(enum) {
        percentage: f32,
        pixels: u32,

        pub fn toPixels(self: Size, parent_dimensions: u32) u32 {
            switch (self) {
                .percentage => |v| {
                    const dim: f32 = @floatFromInt(parent_dimensions);
                    return @intFromFloat(v / 100.0 * dim);
                },
                .pixels => |v| return v,
            }
        }

        pub fn parse(input: []const u8) !Size {
            if (input.len == 0) return error.ValueRequired;

            if (std.mem.endsWith(u8, input, "px")) {
                return .{
                    .pixels = std.fmt.parseInt(
                        u32,
                        input[0 .. input.len - "px".len],
                        10,
                    ) catch return error.InvalidValue,
                };
            }

            if (std.mem.endsWith(u8, input, "%")) {
                const percentage = std.fmt.parseFloat(
                    f32,
                    input[0 .. input.len - "%".len],
                ) catch return error.InvalidValue;

                if (percentage < 0) return error.InvalidValue;
                return .{ .percentage = percentage };
            }

            return error.MissingUnit;
        }

        fn format(self: Size, writer: *std.Io.Writer) !void {
            switch (self) {
                .percentage => |v| try writer.print("{d}%", .{v}),
                .pixels => |v| try writer.print("{}px", .{v}),
            }
        }
    };

    pub const Dimensions = struct {
        width: u32,
        height: u32,
    };

    /// C API structure for QuickTerminalSize
    pub const C = extern struct {
        primary: C.Size,
        secondary: C.Size,

        pub const Size = extern struct {
            tag: Tag,
            value: C.Size.Value,

            /// c_int because it needs to be extern compatible
            pub const Tag = enum(c_int) { none, percentage, pixels };

            pub const Value = extern union {
                percentage: f32,
                pixels: u32,
            };

            pub const none: C.Size = .{ .tag = .none, .value = undefined };

            pub fn percentage(v: f32) C.Size {
                return .{
                    .tag = .percentage,
                    .value = .{ .percentage = v },
                };
            }

            pub fn pixels(v: u32) C.Size {
                return .{
                    .tag = .pixels,
                    .value = .{ .pixels = v },
                };
            }
        };
    };

    pub fn cval(self: QuickTerminalSize) C {
        return .{
            .primary = if (self.primary) |p| switch (p) {
                .percentage => |v| .percentage(v),
                .pixels => |v| .pixels(v),
            } else .none,
            .secondary = if (self.secondary) |s| switch (s) {
                .percentage => |v| .percentage(v),
                .pixels => |v| .pixels(v),
            } else .none,
        };
    }

    pub fn calculate(
        self: QuickTerminalSize,
        position: QuickTerminalPosition,
        dims: Dimensions,
    ) Dimensions {
        switch (position) {
            .left, .right => return .{
                .width = if (self.primary) |v| v.toPixels(dims.width) else 400,
                .height = if (self.secondary) |v| v.toPixels(dims.height) else dims.height,
            },
            .top, .bottom => return .{
                .width = if (self.secondary) |v| v.toPixels(dims.width) else dims.width,
                .height = if (self.primary) |v| v.toPixels(dims.height) else 400,
            },
            .center => if (dims.width >= dims.height) {
                return .{
                    .width = if (self.primary) |v| v.toPixels(dims.width) else 800,
                    .height = if (self.secondary) |v| v.toPixels(dims.height) else 400,
                };
            } else {
                return .{
                    .width = if (self.secondary) |v| v.toPixels(dims.width) else 400,
                    .height = if (self.primary) |v| v.toPixels(dims.height) else 800,
                };
            },
        }
    }

    pub fn parseCLI(self: *QuickTerminalSize, input: ?[]const u8) !void {
        const input_ = input orelse return error.ValueRequired;
        var it = std.mem.splitScalar(u8, input_, ',');

        const primary = std.mem.trim(
            u8,
            it.next() orelse return error.ValueRequired,
            cli.args.whitespace,
        );
        self.primary = try .parse(primary);

        self.secondary = secondary: {
            const secondary = std.mem.trim(
                u8,
                it.next() orelse break :secondary null,
                cli.args.whitespace,
            );
            break :secondary try .parse(secondary);
        };

        if (it.next()) |_| return error.TooManyArguments;
    }

    pub fn clone(self: *const QuickTerminalSize, _: Allocator) Allocator.Error!QuickTerminalSize {
        return .{
            .primary = self.primary,
            .secondary = self.secondary,
        };
    }

    pub fn formatEntry(self: QuickTerminalSize, formatter: formatterpkg.EntryFormatter) !void {
        const primary = self.primary orelse return;

        var buf: [4096]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);

        primary.format(&writer) catch return error.OutOfMemory;
        if (self.secondary) |secondary| {
            writer.writeByte(',') catch return error.OutOfMemory;
            secondary.format(&writer) catch return error.OutOfMemory;
        }

        try formatter.formatEntry([]const u8, writer.buffered());
    }

    test "parse QuickTerminalSize" {
        const testing = std.testing;
        var v: QuickTerminalSize = undefined;

        try v.parseCLI("50%");
        try testing.expectEqual(50, v.primary.?.percentage);
        try testing.expectEqual(null, v.secondary);

        try v.parseCLI("200px");
        try testing.expectEqual(200, v.primary.?.pixels);
        try testing.expectEqual(null, v.secondary);

        try v.parseCLI("50%,200px");
        try testing.expectEqual(50, v.primary.?.percentage);
        try testing.expectEqual(200, v.secondary.?.pixels);

        try testing.expectError(error.ValueRequired, v.parseCLI(null));
        try testing.expectError(error.ValueRequired, v.parseCLI(""));
        try testing.expectError(error.ValueRequired, v.parseCLI("69px,"));
        try testing.expectError(error.TooManyArguments, v.parseCLI("69px,42%,69px"));

        try testing.expectError(error.MissingUnit, v.parseCLI("420"));
        try testing.expectError(error.MissingUnit, v.parseCLI("bobr"));
        try testing.expectError(error.InvalidValue, v.parseCLI("bobr%"));
        try testing.expectError(error.InvalidValue, v.parseCLI("-32%"));
        try testing.expectError(error.InvalidValue, v.parseCLI("-69px"));
    }
    test "calculate QuickTerminalSize" {
        const testing = std.testing;
        const dims_landscape: Dimensions = .{ .width = 2560, .height = 1600 };
        const dims_portrait: Dimensions = .{ .width = 1600, .height = 2560 };

        {
            const size: QuickTerminalSize = .{};
            try testing.expectEqual(
                Dimensions{ .width = 2560, .height = 400 },
                size.calculate(.top, dims_landscape),
            );
            try testing.expectEqual(
                Dimensions{ .width = 400, .height = 1600 },
                size.calculate(.left, dims_landscape),
            );
            try testing.expectEqual(
                Dimensions{ .width = 800, .height = 400 },
                size.calculate(.center, dims_landscape),
            );
            try testing.expectEqual(
                Dimensions{ .width = 400, .height = 800 },
                size.calculate(.center, dims_portrait),
            );
        }
        {
            const size: QuickTerminalSize = .{ .primary = .{ .percentage = 20 } };
            try testing.expectEqual(
                Dimensions{ .width = 2560, .height = 320 },
                size.calculate(.top, dims_landscape),
            );
            try testing.expectEqual(
                Dimensions{ .width = 512, .height = 1600 },
                size.calculate(.left, dims_landscape),
            );
            try testing.expectEqual(
                Dimensions{ .width = 512, .height = 400 },
                size.calculate(.center, dims_landscape),
            );
            try testing.expectEqual(
                Dimensions{ .width = 400, .height = 512 },
                size.calculate(.center, dims_portrait),
            );
        }
        {
            const size: QuickTerminalSize = .{ .primary = .{ .pixels = 600 } };
            try testing.expectEqual(
                Dimensions{ .width = 2560, .height = 600 },
                size.calculate(.top, dims_landscape),
            );
            try testing.expectEqual(
                Dimensions{ .width = 600, .height = 1600 },
                size.calculate(.left, dims_landscape),
            );
            try testing.expectEqual(
                Dimensions{ .width = 600, .height = 400 },
                size.calculate(.center, dims_landscape),
            );
            try testing.expectEqual(
                Dimensions{ .width = 400, .height = 600 },
                size.calculate(.center, dims_portrait),
            );
        }
        {
            const size: QuickTerminalSize = .{
                .primary = .{ .percentage = 69 },
                .secondary = .{ .pixels = 420 },
            };
            try testing.expectEqual(
                Dimensions{ .width = 420, .height = 1104 },
                size.calculate(.top, dims_landscape),
            );
            try testing.expectEqual(
                Dimensions{ .width = 1766, .height = 420 },
                size.calculate(.left, dims_landscape),
            );
            try testing.expectEqual(
                Dimensions{ .width = 1766, .height = 420 },
                size.calculate(.center, dims_landscape),
            );
            try testing.expectEqual(
                Dimensions{ .width = 420, .height = 1766 },
                size.calculate(.center, dims_portrait),
            );
        }
    }
};

/// See quick-terminal-screen
pub const QuickTerminalScreen = enum {
    main,
    mouse,
    all,
};

// See quick-terminal-space-behavior
pub const QuickTerminalSpaceBehavior = enum {
    remain,
    move,
};

/// See quick-terminal-keyboard-interactivity
pub const QuickTerminalKeyboardInteractivity = enum {
    none,
    @"on-demand",
    exclusive,
};

/// See grapheme-width-method
pub const GraphemeWidthMethod = enum {
    legacy,
    unicode,
};

/// See alpha-blending
pub const AlphaBlending = enum {
    native,
    linear,
    @"linear-corrected",

    pub fn isLinear(self: AlphaBlending) bool {
        return switch (self) {
            .native => false,
            .linear, .@"linear-corrected" => true,
        };
    }
};

/// See background-image-position
pub const BackgroundImagePosition = enum {
    @"top-left",
    @"top-center",
    @"top-right",
    @"center-left",
    @"center-center",
    @"center-right",
    @"bottom-left",
    @"bottom-center",
    @"bottom-right",
    center,
};

/// See background-image-fit
pub const BackgroundImageFit = enum {
    contain,
    cover,
    stretch,
    none,
};

/// See freetype-load-flag
pub const FreetypeLoadFlags = @import("font_types.zig").FreetypeLoadFlags;

/// See linux-cgroup
pub const LinuxCgroup = enum {
    never,
    always,
    @"single-instance",
};

/// See async-backend
pub const AsyncBackend = enum {
    auto,
    epoll,
    io_uring,
};

/// See auto-updates
pub const AutoUpdate = enum {
    off,
    check,
    download,
};

/// See background-blur
pub const BackgroundBlur = union(enum) {
    false,
    true,
    radius: u8,

    pub fn parseCLI(self: *BackgroundBlur, input: ?[]const u8) !void {
        const input_ = input orelse {
            // Emulate behavior for bools
            self.* = .true;
            return;
        };

        // Try to parse normal bools
        if (cli.args.parseBool(input_)) |b| {
            self.* = if (b) .true else .false;
            return;
        } else |_| {}

        // Try to parse enums
        if (std.meta.stringToEnum(
            std.meta.Tag(BackgroundBlur),
            input_,
        )) |v| switch (v) {
            inline else => |tag| tag: {
                // We can only parse void types
                const info_ty = @typeInfo(BackgroundBlur).@"union".field_types[@backingInt(tag)];
                if (info_ty != void) break :tag;
                self.* = @unionInit(
                    BackgroundBlur,
                    @tagName(tag),
                    {},
                );
                return;
            },
        };

        self.* = .{ .radius = std.fmt.parseInt(
            u8,
            input_,
            0,
        ) catch return error.InvalidValue };
    }

    pub fn enabled(self: BackgroundBlur) bool {
        return switch (self) {
            .false => false,
            .true => true,
            .radius => |v| v > 0,
        };
    }

    /// Windows has no blur mechanism at all (see the `background-blur` docs),
    /// so this only answers whether the user asked for blur; any positive
    /// radius means the same thing as `true`.
    pub fn win32BlurRequested(self: BackgroundBlur) bool {
        return self.enabled();
    }

    pub fn cval(self: BackgroundBlur) i16 {
        return switch (self) {
            .false => 0,
            .true => 20,
            .radius => |v| v,
        };
    }

    test "BackgroundBlur win32BlurRequested" {
        const testing = std.testing;

        try testing.expect(!(@as(BackgroundBlur, .false)).win32BlurRequested());
        try testing.expect((@as(BackgroundBlur, .true)).win32BlurRequested());
        try testing.expect(!(BackgroundBlur{ .radius = 0 }).win32BlurRequested());
        try testing.expect((BackgroundBlur{ .radius = 42 }).win32BlurRequested());
    }

    pub fn formatEntry(
        self: BackgroundBlur,
        formatter: anytype,
    ) !void {
        switch (self) {
            .false => try formatter.formatEntry(bool, false),
            .true => try formatter.formatEntry(bool, true),
            .radius => |v| try formatter.formatEntry(u8, v),
        }
    }

    test "parse BackgroundBlur" {
        const testing = std.testing;
        var v: BackgroundBlur = undefined;

        try v.parseCLI(null);
        try testing.expectEqual(.true, v);

        try v.parseCLI("true");
        try testing.expectEqual(.true, v);

        try v.parseCLI("false");
        try testing.expectEqual(.false, v);

        try v.parseCLI("42");
        try testing.expectEqual(42, v.radius);

        try testing.expectError(error.InvalidValue, v.parseCLI("macos-glass-regular"));
        try testing.expectError(error.InvalidValue, v.parseCLI("macos-glass-clear"));
        try testing.expectError(error.InvalidValue, v.parseCLI(""));
        try testing.expectError(error.InvalidValue, v.parseCLI("aaaa"));
        try testing.expectError(error.InvalidValue, v.parseCLI("420"));
    }
};

/// See window-decoration
pub const WindowDecoration = enum(c_int) {
    auto,
    client,
    server,
    none,

    /// GTK gobject integration is not used in the Windows-only fork.
    pub const getGObjectType = void;

    pub fn parseCLI(input_: ?[]const u8) !WindowDecoration {
        const input = input_ orelse return .auto;

        return if (cli.args.parseBool(input)) |b|
            if (b) .auto else .none
        else |_| if (std.meta.stringToEnum(WindowDecoration, input)) |v|
            v
        else
            error.InvalidValue;
    }

    test "parse WindowDecoration" {
        const testing = std.testing;

        {
            const v = try WindowDecoration.parseCLI(null);
            try testing.expectEqual(WindowDecoration.auto, v);
        }
        {
            const v = try WindowDecoration.parseCLI("true");
            try testing.expectEqual(WindowDecoration.auto, v);
        }
        {
            const v = try WindowDecoration.parseCLI("false");
            try testing.expectEqual(WindowDecoration.none, v);
        }
        {
            const v = try WindowDecoration.parseCLI("server");
            try testing.expectEqual(WindowDecoration.server, v);
        }
        {
            const v = try WindowDecoration.parseCLI("client");
            try testing.expectEqual(WindowDecoration.client, v);
        }
        {
            const v = try WindowDecoration.parseCLI("auto");
            try testing.expectEqual(WindowDecoration.auto, v);
        }
        {
            const v = try WindowDecoration.parseCLI("none");
            try testing.expectEqual(WindowDecoration.none, v);
        }
        {
            try testing.expectError(error.InvalidValue, WindowDecoration.parseCLI(""));
            try testing.expectError(error.InvalidValue, WindowDecoration.parseCLI("aaaa"));
        }
    }
};

/// See theme
pub const Theme = struct {
    light: []const u8,
    dark: []const u8,

    test "settings theme paths round trip punctuation and escaping" {
        var arena = ArenaAllocator.init(std.testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();
        var single: Theme = undefined;
        const absolute = if (builtin.os.tag == .windows) "C:\\themes\\Last, First=A" else "/themes/Last, First=A";
        try single.parseCLI(alloc, absolute);
        try std.testing.expectEqualStrings(absolute, single.light);
        const theme: Theme = .{ .light = "C:\\themes\\Last, First=A", .dark = "C:\\themes\\dark \"quoted\";#\u{1f680}" };
        const text = try formatterpkg.formatEntryAlloc(Theme, alloc, "theme", theme);
        var parsed: Theme = undefined;
        try parsed.parseCLI(alloc, std.mem.trim(u8, text["theme = ".len..], "\r\n"));
        try std.testing.expectEqualStrings(theme.light, parsed.light);
        try std.testing.expectEqualStrings(theme.dark, parsed.dark);
        for ([_][]const u8{ "Last, First", "Name=Value", "Name:Value", " padded ", "line\nname", "C:\\themes\\Last, First=A" }) |name| {
            const equal: Theme = .{ .light = name, .dark = name };
            const equal_text = try formatterpkg.formatEntryAlloc(Theme, alloc, "theme", equal);
            try parsed.parseCLI(alloc, std.mem.trim(u8, equal_text["theme = ".len..], "\r\n"));
            try std.testing.expectEqualStrings(name, parsed.light);
            try std.testing.expectEqualStrings(name, parsed.dark);
        }
    }

    pub fn parseCLI(self: *Theme, alloc: Allocator, input_: ?[]const u8) !void {
        const input = input_ orelse return error.ValueRequired;
        if (input.len == 0) return error.ValueRequired;
        const trimmed = std.mem.trim(u8, input, cli.args.whitespace);

        // If there is a comma, equal sign, or colon, then we assume that
        // we're parsing a light/dark mode theme pair. Note that "=" isn't
        // actually valid for setting a light/dark mode pair but I anticipate
        // it'll be a common typo.
        //
        // On Windows, a colon at index 1 is a drive letter (e.g. C:\...)
        // and should not trigger light/dark pair parsing.
        const has_colon = if (comptime builtin.target.os.tag == .windows)
            if (std.mem.indexOf(u8, input, ":")) |idx| idx != 1 else false
        else
            std.mem.indexOf(u8, input, ":") != null;
        if (!std.fs.path.isAbsolute(trimmed) and (std.mem.indexOf(u8, input, ",") != null or
            std.mem.indexOf(u8, input, "=") != null or
            has_colon))
        {
            self.* = try cli.args.parseAutoStruct(
                Theme,
                alloc,
                input,
                null,
            );
            return;
        }

        // Set the value to the specified value directly.
        self.* = .{
            .light = try alloc.dupeSentinel(u8, trimmed, 0),
            .dark = self.light,
        };
    }

    /// Expand tilde paths in light/dark theme values.
    pub fn finalize(self: *Theme, alloc: Allocator) Allocator.Error!void {
        var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;

        const light = expandHome(self.light, &buf);
        if (!std.mem.eql(u8, light, self.light))
            self.light = try alloc.dupeSentinel(u8, light, 0);

        const dark = expandHome(self.dark, &buf);
        if (!std.mem.eql(u8, dark, self.dark))
            self.dark = try alloc.dupeSentinel(u8, dark, 0);
    }

    /// Deep copy of the struct. Required by Config.
    pub fn clone(self: *const Theme, alloc: Allocator) Allocator.Error!Theme {
        return .{
            .light = try alloc.dupeSentinel(u8, self.light, 0),
            .dark = try alloc.dupeSentinel(u8, self.dark, 0),
        };
    }

    /// Lossless config value shared by file serialization and the Settings EDIT.
    pub fn formatValue(self: Theme, writer: *std.Io.Writer) !void {
        // Equal pair values may still require pair syntax: a comma-bearing
        // name otherwise looks like a pair, and single values trim whitespace.
        const single_lossless = self.light.len != 0 and
            std.mem.trim(u8, self.light, cli.args.whitespace).len == self.light.len and
            std.mem.indexOfAny(u8, self.light, "\r\n\t\"") == null and
            (std.fs.path.isAbsolute(self.light) or std.mem.indexOfAny(u8, self.light, ",:=\\") == null);
        if (std.mem.eql(u8, self.light, self.dark) and single_lossless) {
            try writer.writeAll(self.light);
            return;
        }
        try writer.writeAll("light:");
        try formatPairValue(writer, self.light);
        try writer.writeAll(",dark:");
        try formatPairValue(writer, self.dark);
    }

    fn formatPairValue(writer: *std.Io.Writer, value: []const u8) !void {
        if (std.mem.indexOfAny(u8, value, ",:=\"\\\r\n\t") != null or
            std.mem.trim(u8, value, cli.args.whitespace).len != value.len)
        {
            try writer.print("\"{f}\"", .{std.zig.fmtString(value)});
        } else try writer.writeAll(value);
    }

    /// Used by Formatter
    pub fn formatEntry(
        self: Theme,
        formatter: formatterpkg.EntryFormatter,
    ) !void {
        try formatter.writer.print("{s} = ", .{formatter.name});
        try self.formatValue(formatter.writer);
        try formatter.writer.writeByte('\n');
    }

    test "parse Theme" {
        const testing = std.testing;
        var arena = ArenaAllocator.init(testing.allocator);
        defer arena.deinit();
        const alloc = arena.allocator();

        // Single
        {
            var v: Theme = undefined;
            try v.parseCLI(alloc, "foo");
            try testing.expectEqualStrings("foo", v.light);
            try testing.expectEqualStrings("foo", v.dark);
        }

        // Single whitespace
        {
            var v: Theme = undefined;
            try v.parseCLI(alloc, "  foo  ");
            try testing.expectEqualStrings("foo", v.light);
            try testing.expectEqualStrings("foo", v.dark);
        }

        // Light/dark
        {
            var v: Theme = undefined;
            try v.parseCLI(alloc, " light:foo,  dark : bar  ");
            try testing.expectEqualStrings("foo", v.light);
            try testing.expectEqualStrings("bar", v.dark);
        }

        // Expand tilde to home
        {
            var environ_map = try testing.environ.createMap(alloc);
            defer environ_map.deinit();

            var home_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            const home = try internal_os.expandHome(
                testing.io,
                &environ_map,
                "~/",
                &home_buf,
            );

            var v: Theme = undefined;
            try v.parseCLI(alloc, "light:~/foo, dark:~/bar");
            try v.finalize(alloc);

            var expected_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
            try testing.expectEqualStrings(
                try std.mem.print(&expected_buf, "{s}foo", .{home}),
                v.light,
            );
            try testing.expectEqualStrings(
                try std.mem.print(&expected_buf, "{s}bar", .{home}),
                v.dark,
            );
        }

        var v: Theme = undefined;
        try testing.expectError(error.ValueRequired, v.parseCLI(alloc, null));
        try testing.expectError(error.ValueRequired, v.parseCLI(alloc, ""));
        try testing.expectError(error.InvalidValue, v.parseCLI(alloc, "light:foo"));
        try testing.expectError(error.InvalidValue, v.parseCLI(alloc, "dark:foo"));
    }
};

pub const Duration = struct {
    /// Duration in nanoseconds
    duration: u64 = 0,

    const units = [_]struct {
        name: []const u8,
        factor: u64,
    }{
        // The order is important as the first factor that matches will be the
        // default unit that is used for formatting.
        .{ .name = "y", .factor = 365 * std.time.ns_per_day },
        .{ .name = "w", .factor = std.time.ns_per_week },
        .{ .name = "d", .factor = std.time.ns_per_day },
        .{ .name = "h", .factor = std.time.ns_per_hour },
        .{ .name = "m", .factor = std.time.ns_per_min },
        .{ .name = "s", .factor = std.time.ns_per_s },
        .{ .name = "ms", .factor = std.time.ns_per_ms },
        .{ .name = "µs", .factor = std.time.ns_per_us },
        .{ .name = "us", .factor = std.time.ns_per_us },
        .{ .name = "ns", .factor = 1 },
    };

    pub fn clone(self: *const Duration, _: Allocator) error{}!Duration {
        return .{ .duration = self.duration };
    }

    pub fn equal(self: Duration, other: Duration) bool {
        return self.duration == other.duration;
    }

    pub fn round(self: Duration, to: u64) Duration {
        return .{ .duration = self.duration / to * to };
    }

    pub fn lte(self: Duration, other: Duration) bool {
        return self.duration <= other.duration;
    }

    pub fn parseCLI(input: ?[]const u8) !Duration {
        var remaining = input orelse return error.ValueRequired;

        var value: ?u64 = null;
        while (remaining.len > 0) {
            // Skip over whitespace before the number
            while (remaining.len > 0 and std.ascii.isWhitespace(remaining[0])) {
                remaining = remaining[1..];
            }

            // There was whitespace at the end, that's OK
            if (remaining.len == 0) break;

            // Find the longest number
            const number: u64 = number: {
                var prev_number: ?u64 = null;
                var prev_remaining: ?[]const u8 = null;
                for (1..remaining.len + 1) |index| {
                    prev_number = std.fmt.parseUnsigned(u64, remaining[0..index], 10) catch {
                        if (prev_remaining) |prev| remaining = prev;
                        break :number prev_number;
                    };
                    prev_remaining = remaining[index..];
                }
                if (prev_remaining) |prev| remaining = prev;
                break :number prev_number;
            } orelse return error.InvalidValue;

            // A number without a unit is invalid unless the number is
            // exactly zero. In that case, the unit is unambiguous since
            // its all the same.
            if (remaining.len == 0) {
                if (number == 0) {
                    value = 0;
                    break;
                }

                return error.InvalidValue;
            }

            // Find the longest matching unit. Needs to be the longest matching
            // to distinguish 'm' from 'ms'.
            const factor = factor: {
                var prev_factor: ?u64 = null;
                var prev_index: ?usize = null;
                for (1..remaining.len + 1) |index| {
                    const next_factor = next: {
                        for (units) |unit| {
                            if (std.mem.eql(u8, unit.name, remaining[0..index])) {
                                break :next unit.factor;
                            }
                        }
                        break :next null;
                    };
                    if (next_factor) |next| {
                        prev_factor = next;
                        prev_index = index;
                    }
                }
                if (prev_index) |index| {
                    remaining = remaining[index..];
                }
                break :factor prev_factor;
            } orelse return error.InvalidValue;

            // Add our time value to the total. Avoid overflow with saturating math.
            const diff = std.math.mul(u64, number, factor) catch std.math.maxInt(u64);
            value = (value orelse 0) +| diff;
        }

        return if (value) |v| .{ .duration = v } else error.ValueRequired;
    }

    pub fn formatEntry(self: Duration, formatter: formatterpkg.EntryFormatter) !void {
        var buf: [64]u8 = undefined;
        var writer: std.Io.Writer = .fixed(&buf);
        try self.format(&writer);
        try formatter.formatEntry([]const u8, writer.buffered());
    }

    pub fn format(
        self: Duration,
        writer: *std.Io.Writer,
    ) !void {
        var value = self.duration;
        var i: usize = 0;
        for (units) |unit| {
            if (value >= unit.factor) {
                if (i > 0) writer.writeAll(" ") catch unreachable;
                const remainder = value % unit.factor;
                const quotient = (value - remainder) / unit.factor;
                writer.print("{d}{s}", .{ quotient, unit.name }) catch unreachable;
                value = remainder;
                i += 1;
            }
        }
    }

    pub fn cval(self: Duration) usize {
        return @intCast(self.asMilliseconds());
    }

    /// Convenience function to convert to milliseconds since many OS and
    /// library timing functions operate on that timescale.
    pub fn asMilliseconds(self: Duration) c_uint {
        const ms: u64 = std.math.divTrunc(
            u64,
            self.duration,
            std.time.ns_per_ms,
        ) catch std.math.maxInt(c_uint);
        return std.math.cast(c_uint, ms) orelse std.math.maxInt(c_uint);
    }
};

pub const WindowPadding = struct {
    const Self = @This();

    top_left: u32 = 0,
    bottom_right: u32 = 0,

    pub fn clone(self: Self, _: Allocator) error{}!Self {
        return self;
    }

    pub fn equal(self: Self, other: Self) bool {
        return std.meta.eql(self, other);
    }

    pub fn parseCLI(input_: ?[]const u8) !WindowPadding {
        const input = input_ orelse return error.ValueRequired;
        const whitespace = " \t";

        if (std.mem.indexOf(u8, input, ",")) |idx| {
            const input_left = std.mem.trim(u8, input[0..idx], whitespace);
            const input_right = std.mem.trim(u8, input[idx + 1 ..], whitespace);
            const left = std.fmt.parseInt(u32, input_left, 10) catch
                return error.InvalidValue;
            const right = std.fmt.parseInt(u32, input_right, 10) catch
                return error.InvalidValue;
            return .{ .top_left = left, .bottom_right = right };
        } else {
            const value = std.fmt.parseInt(
                u32,
                std.mem.trim(u8, input, whitespace),
                10,
            ) catch return error.InvalidValue;
            return .{ .top_left = value, .bottom_right = value };
        }
    }

    pub fn formatEntry(self: Self, formatter: formatterpkg.EntryFormatter) !void {
        var buf: [128]u8 = undefined;
        if (self.top_left == self.bottom_right) {
            try formatter.formatEntry(
                []const u8,
                std.mem.print(
                    &buf,
                    "{}",
                    .{self.top_left},
                ) catch return error.OutOfMemory,
            );
        } else {
            try formatter.formatEntry(
                []const u8,
                std.mem.print(
                    &buf,
                    "{},{}",
                    .{ self.top_left, self.bottom_right },
                ) catch return error.OutOfMemory,
            );
        }
    }

    test "parse WindowPadding" {
        const testing = std.testing;

        {
            const v = try WindowPadding.parseCLI("100");
            try testing.expectEqual(WindowPadding{
                .top_left = 100,
                .bottom_right = 100,
            }, v);
        }

        {
            const v = try WindowPadding.parseCLI("100,200");
            try testing.expectEqual(WindowPadding{
                .top_left = 100,
                .bottom_right = 200,
            }, v);
        }

        // Trim whitespace
        {
            const v = try WindowPadding.parseCLI(" 100 , 200 ");
            try testing.expectEqual(WindowPadding{
                .top_left = 100,
                .bottom_right = 200,
            }, v);
        }

        try testing.expectError(error.ValueRequired, WindowPadding.parseCLI(null));
        try testing.expectError(error.InvalidValue, WindowPadding.parseCLI(""));
        try testing.expectError(error.InvalidValue, WindowPadding.parseCLI("a"));
    }
};

/// See scrollbar
pub const Scrollbar = enum {
    system,
    never,
};

/// See scroll-to-bottom
pub const ScrollToBottom = packed struct {
    keystroke: bool = true,
    output: bool = false,

    pub const default: ScrollToBottom = .{};
};

/// See notify-on-command-finish
pub const NotifyOnCommandFinish = enum {
    never,
    unfocused,
    always,
};

/// See notify-on-command-finish-action
pub const NotifyOnCommandFinishAction = packed struct {
    bell: bool = true,
    notify: bool = false,
};

test "parse duration" {
    inline for (Duration.units) |unit| {
        var buf: [16]u8 = undefined;
        const t = try std.mem.print(&buf, "0{s}", .{unit.name});
        const d = try Duration.parseCLI(t);
        try std.testing.expectEqual(@as(u64, 0), d.duration);
    }

    inline for (Duration.units) |unit| {
        var buf: [16]u8 = undefined;
        const t = try std.mem.print(&buf, "1{s}", .{unit.name});
        const d = try Duration.parseCLI(t);
        try std.testing.expectEqual(unit.factor, d.duration);
    }

    {
        const d = try Duration.parseCLI("0");
        try std.testing.expectEqual(@as(u64, 0), d.duration);
    }

    {
        const d = try Duration.parseCLI("100ns");
        try std.testing.expectEqual(@as(u64, 100), d.duration);
    }

    {
        const d = try Duration.parseCLI("1µs");
        try std.testing.expectEqual(@as(u64, 1000), d.duration);
    }

    {
        const d = try Duration.parseCLI("1µs1ns");
        try std.testing.expectEqual(@as(u64, 1001), d.duration);
    }

    {
        const d = try Duration.parseCLI("1µs 1ns");
        try std.testing.expectEqual(@as(u64, 1001), d.duration);
    }

    {
        const d = try Duration.parseCLI(" 1µs1ns");
        try std.testing.expectEqual(@as(u64, 1001), d.duration);
    }

    {
        const d = try Duration.parseCLI("1µs1ns ");
        try std.testing.expectEqual(@as(u64, 1001), d.duration);
    }

    {
        const d = try Duration.parseCLI("30s");
        try std.testing.expectEqual(@as(u64, 30 * std.time.ns_per_s), d.duration);
    }

    {
        const d = try Duration.parseCLI("584y 49w 23h 34m 33s 709ms 551µs 615ns");
        try std.testing.expectEqual(std.math.maxInt(u64), d.duration);
    }

    // Overflow
    {
        const d = try Duration.parseCLI("600y");
        try std.testing.expectEqual(std.math.maxInt(u64), d.duration);
    }

    // Repeated units
    {
        const d = try Duration.parseCLI("100ns100ns");
        try std.testing.expectEqual(@as(u64, 200), d.duration);
    }

    try std.testing.expectError(error.ValueRequired, Duration.parseCLI(null));
    try std.testing.expectError(error.ValueRequired, Duration.parseCLI(""));
    try std.testing.expectError(error.InvalidValue, Duration.parseCLI("1"));
    try std.testing.expectError(error.InvalidValue, Duration.parseCLI("s"));
    try std.testing.expectError(error.InvalidValue, Duration.parseCLI("1x"));
    try std.testing.expectError(error.InvalidValue, Duration.parseCLI("1 "));
}

test "settings config parser rejects nonfinite font size and opacity" {
    var cfg = try Config.default(std.testing.allocator);
    defer cfg.deinit();
    const alloc = cfg._arena.?.allocator();
    inline for (.{ "font-size", "background-opacity" }) |key| {
        for ([_][]const u8{ "nan", "inf", "-inf", "1e999" }) |text| {
            try std.testing.expectError(error.InvalidValue, cli.args.parseIntoField(Config, alloc, &cfg, key, text));
        }
    }
}

test "test format" {
    inline for (Duration.units) |unit| {
        const d: Duration = .{ .duration = unit.factor };
        var actual_buf: [16]u8 = undefined;
        const actual = try std.mem.print(&actual_buf, "{f}", .{d});
        var expected_buf: [16]u8 = undefined;
        const expected = if (!std.mem.eql(u8, unit.name, "us"))
            try std.mem.print(&expected_buf, "1{s}", .{unit.name})
        else
            "1µs";
        try std.testing.expectEqualSlices(u8, expected, actual);
    }
}

test "test entryFormatter" {
    var buf: std.Io.Writer.Allocating = .init(std.testing.allocator);
    defer buf.deinit();

    var p: Duration = .{ .duration = std.math.maxInt(u64) };
    try p.formatEntry(formatterpkg.entryFormatter("a", &buf.writer));
    try std.testing.expectEqualStrings("a = 584y 49w 23h 34m 33s 709ms 551µs 615ns\n", buf.written());
}

const TestIterator = struct {
    data: []const []const u8,
    i: usize = 0,

    pub fn next(self: *TestIterator) ?[]const u8 {
        if (self.i >= self.data.len) return null;
        const result = self.data[self.i];
        self.i += 1;
        return result;
    }
};

test "parse hook: invalid command" {
    const testing = std.testing;
    var cfg = try Config.default(testing.allocator);
    defer cfg.deinit();
    const alloc = cfg._arena.?.allocator();

    var it: TestIterator = .{ .data = &.{"foo"} };
    try testing.expect(try cfg.parseManuallyHook(alloc, "--command", &it));
    try testing.expect(cfg.command == null);
}

test "parse e: command only" {
    const testing = std.testing;
    var cfg = try Config.default(testing.allocator);
    defer cfg.deinit();
    const alloc = cfg._arena.?.allocator();

    var it: TestIterator = .{ .data = &.{"foo"} };
    try testing.expect(!try cfg.parseManuallyHook(alloc, "-e", &it));

    const cmd = cfg.@"initial-command".?;
    try testing.expect(cmd == .direct);
    try testing.expectEqual(cmd.direct.len, 1);
    try testing.expectEqualStrings(cmd.direct[0], "foo");
}

test "parse e: command and args" {
    const testing = std.testing;
    var cfg = try Config.default(testing.allocator);
    defer cfg.deinit();
    const alloc = cfg._arena.?.allocator();

    var it: TestIterator = .{ .data = &.{ "echo", "foo", "bar baz" } };
    try testing.expect(!try cfg.parseManuallyHook(alloc, "-e", &it));

    const cmd = cfg.@"initial-command".?;
    try testing.expect(cmd == .direct);
    try testing.expectEqual(cmd.direct.len, 3);
    try testing.expectEqualStrings(cmd.direct[0], "echo");
    try testing.expectEqualStrings(cmd.direct[1], "foo");
    try testing.expectEqualStrings(cmd.direct[2], "bar baz");
}

test "clone default" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var source = try Config.default(alloc);
    defer source.deinit();
    var dest = try source.clone(alloc);
    defer dest.deinit();

    // Should have no changes
    var it = source.changeIterator(&dest);
    try testing.expectEqual(@as(?Key, null), it.next());

    // I want to do this but this doesn't work (the API doesn't work)
    // try testing.expectEqualDeep(dest, source);
}

test "clone command C view survives source config deinit" {
    const testing = std.testing;
    var copy = copy: {
        var source = try Config.default(testing.allocator);
        defer source.deinit();
        const alloc = source._arena.?.allocator();
        try source.@"command-palette-entry".parseCLI(alloc, "title:Custom,action:open_config");
        var result = try source.clone(testing.allocator);
        errdefer result.deinit();
        const original = source.@"command-palette-entry".cval();
        const cloned = result.@"command-palette-entry".cval();
        try testing.expectEqual(original.len, cloned.len);
        // Assert ownership before deinit so broken clones fail without UAF.
        const custom = cloned.len - 1;
        try testing.expect(original.commands[custom].action != cloned.commands[custom].action);
        try testing.expect(original.commands[custom].title != cloned.commands[custom].title);
        break :copy result;
    };
    defer copy.deinit();
    const commands = copy.@"command-palette-entry".cval();
    try testing.expectEqual(inputpkg.command.defaults.len + 1, commands.len);
    for (inputpkg.command.defaultsC, 0..) |expected, i| {
        try testing.expectEqualStrings(std.mem.span(expected.action), std.mem.span(commands.commands[i].action));
        try testing.expectEqualStrings(std.mem.span(expected.title), std.mem.span(commands.commands[i].title));
    }
    const custom = commands.commands[commands.len - 1];
    // Since Ghostty 1.4 `open_config` has a parameter, which the entry left
    // at its default and the C view writes out, as `+list-keybinds` does.
    try testing.expectEqualStrings("open_config:os_open", std.mem.span(custom.action));
    try testing.expectEqualStrings("Custom", std.mem.span(custom.title));
    try testing.expectEqualStrings("", std.mem.span(custom.description));

    // Clearing the palette must stay empty through another complete clone.
    try copy.@"command-palette-entry".parseCLI(copy._arena.?.allocator(), "clear");
    var empty = try copy.clone(testing.allocator);
    defer empty.deinit();
    try testing.expectEqual(@as(usize, 0), empty.@"command-palette-entry".cval().len);
}

test "command-palette-entry in a config file: clear empties the palette, an empty value restores the defaults" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var cleared = try Config.default(alloc);
    defer cleared.deinit();
    var clear_reader: std.Io.Reader = .fixed(
        "command-palette-entry = clear\ncommand-palette-entry = title:Custom,action:open_config\n",
    );
    try cleared.loadReader(alloc, &clear_reader, "C:\\noctty-test\\config.ghostty");
    try testing.expect(cleared._diagnostics.empty());
    try testing.expectEqual(@as(usize, 1), cleared.@"command-palette-entry".cval().len);
    try testing.expectEqualStrings("Custom", cleared.@"command-palette-entry".value.items[0].title);

    var restored = try Config.default(alloc);
    defer restored.deinit();
    var restore_reader: std.Io.Reader = .fixed(
        "command-palette-entry = clear\ncommand-palette-entry =\n",
    );
    try restored.loadReader(alloc, &restore_reader, "C:\\noctty-test\\config.ghostty");
    try testing.expect(restored._diagnostics.empty());
    try testing.expectEqual(inputpkg.command.defaults.len, restored.@"command-palette-entry".cval().len);
}

test "a config shared with upstream 1.4 on macOS or Linux loads its platform keys without a problem" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    var reader: std.Io.Reader = .fixed(
        "drag-handle = never\n" ++
            "scrollback-compression = false\n" ++
            "gtk-tabs-inverted = true\n" ++
            "gtk-horizontal-tab-scroll = false\n",
    );
    try cfg.loadReader(alloc, &reader, "C:\\noctty-test\\config.ghostty");
    try testing.expect(cfg._diagnostics.empty());
    try testing.expectEqual(DragHandle.never, cfg.@"drag-handle");
    try testing.expect(!cfg.@"scrollback-compression");
}

test "default quit-after-last-window-closed is enabled in the Windows fork" {
    const testing = std.testing;

    var cfg = try Config.default(testing.allocator);
    defer cfg.deinit();

    try testing.expect(cfg.@"quit-after-last-window-closed");
}

test "window session scrollback defaults off and clamps the configured line count" {
    const testing = std.testing;

    var cfg = try Config.default(testing.allocator);
    defer cfg.deinit();
    try testing.expectEqual(@as(u32, 0), cfg.@"window-save-state-scrollback");

    cfg.@"window-save-state-scrollback" = window_save_state_scrollback_max_lines + 1;
    try cfg.finalize();
    try testing.expectEqual(
        window_save_state_scrollback_max_lines,
        cfg.@"window-save-state-scrollback",
    );
}

test "clone preserves conditional state" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var a = try Config.default(alloc);
    defer a.deinit();
    a._conditional_state.theme = .dark;
    try testing.expectEqual(.dark, a._conditional_state.theme);
    var dest = try a.clone(alloc);
    defer dest.deinit();

    // Should have no changes
    var it = a.changeIterator(&dest);
    try testing.expectEqual(@as(?Key, null), it.next());

    // Should have the same conditional state
    try testing.expectEqual(.dark, dest._conditional_state.theme);
}

test "clone can then change conditional state" {
    // This tests a particular bug sequence where:
    //   1. Load light
    //   2. Convert to dark
    //   3. Clone dark
    //   4. Convert to light
    //   5. Config is still dark (bug)
    const testing = std.testing;
    const alloc = testing.allocator;
    var arena = ArenaAllocator.init(alloc);
    defer arena.deinit();
    const alloc_arena = arena.allocator();

    // Setup our test theme
    var td = try internal_os.TempDir.init();
    defer td.deinit();
    var buf: [4096]u8 = undefined;
    {
        var file = try td.dir.createFile(testing.io, "theme_light", .{});
        defer file.close(testing.io);
        var writer = file.writer(testing.io, &buf);
        try writer.interface.writeAll(@embedFile("testdata/theme_light"));
        try writer.end();
    }
    {
        var file = try td.dir.createFile(testing.io, "theme_dark", .{});
        defer file.close(testing.io);
        var writer = file.writer(testing.io, &buf);
        try writer.interface.writeAll(@embedFile("testdata/theme_dark"));
        try writer.end();
    }
    var light_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const light = light_buf[0..try td.dir.realPathFile(testing.io, "theme_light", &light_buf)];
    var dark_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dark = dark_buf[0..try td.dir.realPathFile(testing.io, "theme_dark", &dark_buf)];

    var cfg_light = try Config.default(alloc);
    defer cfg_light.deinit();
    var it: TestIterator = .{ .data = &.{
        try alloc_arena.print(
            "--theme=light:{s},dark:{s}",
            .{ light, dark },
        ),
    } };
    try cfg_light.loadIter(alloc, &it);
    try cfg_light.finalize();

    var cfg_dark = (try cfg_light.changeConditionalState(.{ .theme = .dark })).?;
    defer cfg_dark.deinit();

    try testing.expectEqual(Color{
        .r = 0xEE,
        .g = 0xEE,
        .b = 0xEE,
    }, cfg_dark.background);

    var cfg_clone = try cfg_dark.clone(alloc);
    defer cfg_clone.deinit();
    try testing.expectEqual(Color{
        .r = 0xEE,
        .g = 0xEE,
        .b = 0xEE,
    }, cfg_clone.background);

    var cfg_light2 = (try cfg_clone.changeConditionalState(.{ .theme = .light })).?;
    defer cfg_light2.deinit();
    try testing.expectEqual(Color{
        .r = 0xFF,
        .g = 0xFF,
        .b = 0xFF,
    }, cfg_light2.background);
}

test "clone preserves conditional set" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    var it: TestIterator = .{ .data = &.{
        "--theme=light:foo,dark:bar",
        "--window-theme=auto",
    } };
    try cfg.loadIter(alloc, &it);
    try cfg.finalize();

    var clone1 = try cfg.clone(alloc);
    defer clone1.deinit();

    try testing.expect(clone1._conditional_set.contains(.theme));
}

test "quick-terminal-screen accepts all" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    var it: TestIterator = .{ .data = &.{
        "--quick-terminal-screen=all",
    } };
    try cfg.loadIter(alloc, &it);
    try cfg.finalize();

    try testing.expectEqual(QuickTerminalScreen.all, cfg.@"quick-terminal-screen");
}

test "working-directory expands tilde" {
    const testing = std.testing;
    const io = testing.io;
    const alloc = testing.allocator;
    var environ_map = try testing.environ.createMap(testing.allocator);
    defer environ_map.deinit();

    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    var it: TestIterator = .{ .data = &.{
        "--working-directory=~/projects/ghostty",
    } };
    try cfg.loadIter(alloc, &it);
    try cfg.finalize();

    var buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const expected = internal_os.expandHome(
        io,
        &environ_map,
        "~/projects/ghostty",
        &buf,
    ) catch "~/projects/ghostty";
    try testing.expectEqualStrings(expected, cfg.@"working-directory".?.value().?);
}

test "changed" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var source = try Config.default(alloc);
    defer source.deinit();
    var dest = try source.clone(alloc);
    defer dest.deinit();
    dest.@"font-thicken" = true;

    try testing.expect(source.changed(&dest, .@"font-thicken"));
    try testing.expect(!source.changed(&dest, .@"font-size"));
}

test "changeConditionalState ignores irrelevant changes" {
    const testing = std.testing;
    const alloc = testing.allocator;

    {
        var cfg = try Config.default(alloc);
        defer cfg.deinit();
        var it: TestIterator = .{ .data = &.{
            "--theme=foo",
        } };
        try cfg.loadIter(alloc, &it);
        try cfg.finalize();

        try testing.expect(try cfg.changeConditionalState(
            .{ .theme = .dark },
        ) == null);
    }
}

test "conditional replay preserves diagnostic locations" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    var reader: std.Io.Reader = .fixed(
        "# a comment still counts as a line\n" ++
            "theme = light:missing-theme02-light,dark:missing-theme02-dark\n" ++
            "font-szie = 14\n" ++
            "font-size = invalid\n",
    );
    const path = "C:/theme02/config.ghostty";
    try cfg.loadReader(alloc, &reader, path);
    try cfg.finalize();

    var dark = (try cfg.changeConditionalState(.{ .theme = .dark })).?;
    defer dark.deinit();
    for ([_]*const Config{ &cfg, &dark }) |config| {
        var found: usize = 0;
        for (config._diagnostics.list.items) |diag| {
            const line: usize = if (std.mem.eql(u8, diag.key, "font-szie")) 3 else if (std.mem.eql(u8, diag.key, "font-size")) 4 else continue;
            try testing.expectEqual(cli.Location.Key.file, std.meta.activeTag(diag.location));
            try testing.expectEqualStrings(path, diag.location.file.path);
            try testing.expectEqual(line, diag.location.file.line);
            found += 1;
        }
        try testing.expectEqual(@as(usize, 2), found);
    }
}

test "conditional replay preserves CLI diagnostic locations" {
    const testing = std.testing;
    for ([_][]const u8{ "--font-szie=14", "-e" }) |arg| {
        var cfg = try Config.default(testing.allocator);
        defer cfg.deinit();
        var it: cli.args.ArgsIterator(cli.args.SliceIterator) = .{
            .iterator = .{ .slice = &.{arg} },
        };
        try cfg.loadIter(testing.allocator, &it);
        cfg._conditional_set.insert(.theme);
        var replayed = (try cfg.changeConditionalState(.{ .theme = .dark })).?;
        defer replayed.deinit();
        try testing.expectEqual(@as(usize, 1), replayed._diagnostics.list.items.len);
        try testing.expectEqualDeep(cli.Location{ .cli = 1 }, replayed._diagnostics.list.items[0].location);
    }
}

test "conditional replay retains theme locations after source config is freed" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var td = try internal_os.TempDir.init();
    defer td.deinit();
    try td.dir.writeFile(std.testing.io, .{ .sub_path = "light", .data = "# light\nfont-szie = 14\n" });
    try td.dir.writeFile(std.testing.io, .{ .sub_path = "dark", .data = "# dark\n# second comment\nfont-szie = 15\n" });
    var light_buf: [std.fs.max_path_bytes]u8 = undefined;
    var dark_buf: [std.fs.max_path_bytes]u8 = undefined;
    const light_path = light_buf[0..try td.dir.realPathFile(std.testing.io, "light", &light_buf)];
    const dark_path = dark_buf[0..try td.dir.realPathFile(std.testing.io, "dark", &dark_buf)];
    const text = try std.fmt.allocPrint(alloc, "theme = light:{s},dark:{s}\nfont-size = invalid\n", .{ light_path, dark_path });
    defer alloc.free(text);
    var source_path = "C:/theme02/config.ghostty".*;
    var cfg = cloned: {
        var source = try Config.default(alloc);
        defer source.deinit();
        var reader: std.Io.Reader = .fixed(text);
        try source.loadReader(alloc, &reader, &source_path);
        try source.finalize();
        break :cloned try source.clone(alloc);
    };
    defer cfg.deinit();
    @memset(&source_path, 'x');

    var dark = (try cfg.changeConditionalState(.{ .theme = .dark })).?;
    defer dark.deinit();
    var light = (try dark.changeConditionalState(.{ .theme = .light })).?;
    defer light.deinit();
    for ([_]*const Config{ &cfg, &dark, &light }, 0..) |config, i| {
        try testing.expectEqual(@as(usize, 2), config._diagnostics.list.items.len);
        for (config._diagnostics.list.items) |diag| {
            try testing.expectEqual(cli.Location.Key.file, std.meta.activeTag(diag.location));
            if (std.mem.eql(u8, diag.key, "font-szie")) {
                try testing.expectEqualStrings(if (i == 1) dark_path else light_path, diag.location.file.path);
                try testing.expectEqual(@as(usize, if (i == 1) 3 else 2), diag.location.file.line);
            } else {
                try testing.expectEqualStrings("font-size", diag.key);
                try testing.expectEqualStrings("C:/theme02/config.ghostty", diag.location.file.path);
                try testing.expectEqual(@as(usize, 2), diag.location.file.line);
            }
        }
    }
}

test "changeConditionalState applies relevant changes" {
    const testing = std.testing;
    const alloc = testing.allocator;

    {
        var cfg = try Config.default(alloc);
        defer cfg.deinit();
        var it: TestIterator = .{ .data = &.{
            "--theme=light:foo,dark:bar",
        } };
        try cfg.loadIter(alloc, &it);
        try cfg.finalize();

        var cfg2 = (try cfg.changeConditionalState(.{ .theme = .dark })).?;
        defer cfg2.deinit();

        try testing.expect(cfg2._conditional_set.contains(.theme));
    }
}
test "theme loading" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var arena = ArenaAllocator.init(alloc);
    defer arena.deinit();
    const alloc_arena = arena.allocator();

    // Setup our test theme
    var td = try internal_os.TempDir.init();
    defer td.deinit();
    var buf: [4096]u8 = undefined;
    {
        var file = try td.dir.createFile(testing.io, "theme", .{});
        defer file.close(testing.io);
        var writer = file.writer(testing.io, &buf);
        try writer.interface.writeAll(@embedFile("testdata/theme_simple"));
        try writer.end();
    }
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try td.dir.realPathFile(testing.io, "theme", &path_buf)];

    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    var it: TestIterator = .{ .data = &.{
        try alloc_arena.print("--theme={s}", .{path}),
    } };
    try cfg.loadIter(alloc, &it);
    try cfg.finalize();

    try testing.expectEqual(Color{
        .r = 0x12,
        .g = 0x3A,
        .b = 0xBC,
    }, cfg.background);

    // Not a conditional theme
    try testing.expect(!cfg._conditional_set.contains(.theme));
}

test "theme loading preserves conditional state" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var arena = ArenaAllocator.init(alloc);
    defer arena.deinit();
    const alloc_arena = arena.allocator();

    // Setup our test theme
    var td = try internal_os.TempDir.init();
    defer td.deinit();
    var buf: [4096]u8 = undefined;
    {
        var file = try td.dir.createFile(testing.io, "theme", .{});
        defer file.close(testing.io);
        var writer = file.writer(testing.io, &buf);
        try writer.interface.writeAll(@embedFile("testdata/theme_simple"));
        try writer.end();
    }
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try td.dir.realPathFile(testing.io, "theme", &path_buf)];

    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    cfg._conditional_state = .{ .theme = .dark };
    var it: TestIterator = .{ .data = &.{
        try alloc_arena.print("--theme={s}", .{path}),
    } };
    try cfg.loadIter(alloc, &it);
    try cfg.finalize();

    try testing.expect(cfg._conditional_state.theme == .dark);
}

test "theme priority is lower than config" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var arena = ArenaAllocator.init(alloc);
    defer arena.deinit();
    const alloc_arena = arena.allocator();

    // Setup our test theme
    var td = try internal_os.TempDir.init();
    defer td.deinit();
    var buf: [4096]u8 = undefined;
    {
        var file = try td.dir.createFile(testing.io, "theme", .{});
        defer file.close(testing.io);
        var writer = file.writer(testing.io, &buf);
        try writer.interface.writeAll(@embedFile("testdata/theme_simple"));
        try writer.end();
    }
    var path_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const path = path_buf[0..try td.dir.realPathFile(testing.io, "theme", &path_buf)];

    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    var it: TestIterator = .{ .data = &.{
        "--background=#ABCDEF",
        try alloc_arena.print("--theme={s}", .{path}),
    } };
    try cfg.loadIter(alloc, &it);
    try cfg.finalize();

    try testing.expectEqual(Color{
        .r = 0xAB,
        .g = 0xCD,
        .b = 0xEF,
    }, cfg.background);
}

test "theme loading correct light/dark" {
    const testing = std.testing;
    const alloc = testing.allocator;
    var arena = ArenaAllocator.init(alloc);
    defer arena.deinit();
    const alloc_arena = arena.allocator();

    // Setup our test theme
    var td = try internal_os.TempDir.init();
    defer td.deinit();
    var buf: [4096]u8 = undefined;
    {
        var file = try td.dir.createFile(testing.io, "theme_light", .{});
        defer file.close(testing.io);
        var writer = file.writer(testing.io, &buf);
        try writer.interface.writeAll(@embedFile("testdata/theme_light"));
        try writer.end();
    }
    {
        var file = try td.dir.createFile(testing.io, "theme_dark", .{});
        defer file.close(testing.io);
        var writer = file.writer(testing.io, &buf);
        try writer.interface.writeAll(@embedFile("testdata/theme_dark"));
        try writer.end();
    }
    var light_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const light = light_buf[0..try td.dir.realPathFile(testing.io, "theme_light", &light_buf)];
    var dark_buf: [std.Io.Dir.max_path_bytes]u8 = undefined;
    const dark = dark_buf[0..try td.dir.realPathFile(testing.io, "theme_dark", &dark_buf)];

    // Light
    {
        var cfg = try Config.default(alloc);
        defer cfg.deinit();
        var it: TestIterator = .{ .data = &.{
            try alloc_arena.print(
                "--theme=light:{s},dark:{s}",
                .{ light, dark },
            ),
        } };
        try cfg.loadIter(alloc, &it);
        try cfg.finalize();

        try testing.expectEqual(Color{
            .r = 0xFF,
            .g = 0xFF,
            .b = 0xFF,
        }, cfg.background);
    }

    // Dark
    {
        var cfg = try Config.default(alloc);
        defer cfg.deinit();
        cfg._conditional_state = .{ .theme = .dark };
        var it: TestIterator = .{ .data = &.{
            try alloc_arena.print(
                "--theme=light:{s},dark:{s}",
                .{ light, dark },
            ),
        } };
        try cfg.loadIter(alloc, &it);
        try cfg.finalize();

        try testing.expectEqual(Color{
            .r = 0xEE,
            .g = 0xEE,
            .b = 0xEE,
        }, cfg.background);
    }

    // Light to Dark
    {
        var cfg = try Config.default(alloc);
        defer cfg.deinit();
        var it: TestIterator = .{ .data = &.{
            try alloc_arena.print(
                "--theme=light:{s},dark:{s}",
                .{ light, dark },
            ),
        } };
        try cfg.loadIter(alloc, &it);
        try cfg.finalize();

        var new = (try cfg.changeConditionalState(.{ .theme = .dark })).?;
        defer new.deinit();
        try testing.expectEqual(Color{
            .r = 0xEE,
            .g = 0xEE,
            .b = 0xEE,
        }, new.background);
    }
}

test "theme specifying light/dark changes window-theme from auto" {
    const testing = std.testing;
    const alloc = testing.allocator;

    {
        var cfg = try Config.default(alloc);
        defer cfg.deinit();
        var it: TestIterator = .{ .data = &.{
            "--theme=light:foo,dark:bar",
            "--window-theme=auto",
        } };
        try cfg.loadIter(alloc, &it);
        try cfg.finalize();

        try testing.expect(cfg.@"window-theme" == .system);
    }
}

test "theme specifying light/dark sets theme usage in conditional state" {
    const testing = std.testing;
    const alloc = testing.allocator;

    {
        var cfg = try Config.default(alloc);
        defer cfg.deinit();
        var it: TestIterator = .{ .data = &.{
            "--theme=light:foo,dark:bar",
            "--window-theme=auto",
        } };
        try cfg.loadIter(alloc, &it);
        try cfg.finalize();

        try testing.expect(cfg.@"window-theme" == .system);
        try testing.expect(cfg._conditional_set.contains(.theme));
    }
}

test "scrollback limits" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    // The fork keeps its 1.3 default of 10 MB where upstream 1.4 has 50 MB.
    // Whether to take 50 MB is still open (Qg10-1 in
    // plans/stone-1a/drift-decisions.tsv).
    try testing.expectEqual(
        @as(usize, 10_000_000),
        cfg.@"scrollback-limit-bytes".value,
    );
    try testing.expectEqual(
        std.math.maxInt(usize),
        cfg.@"scrollback-limit-lines".value,
    );

    var it: TestIterator = .{ .data = &.{
        "--scrollback-limit-bytes=1234",
        "--scrollback-limit-lines=567",
    } };
    try cfg.loadIter(alloc, &it);

    try testing.expectEqual(
        @as(usize, 1234),
        cfg.@"scrollback-limit-bytes".value,
    );
    try testing.expectEqual(
        @as(usize, 567),
        cfg.@"scrollback-limit-lines".value,
    );

    var unlimited_it: TestIterator = .{ .data = &.{
        "--scrollback-limit-bytes=unlimited",
        "--scrollback-limit-lines=unlimited",
    } };
    try cfg.loadIter(alloc, &unlimited_it);

    try testing.expectEqual(
        std.math.maxInt(usize),
        cfg.@"scrollback-limit-bytes".value,
    );
    try testing.expectEqual(
        std.math.maxInt(usize),
        cfg.@"scrollback-limit-lines".value,
    );

    var reset_it: TestIterator = .{ .data = &.{
        "--scrollback-limit-bytes=",
        "--scrollback-limit-lines=",
    } };
    try cfg.loadIter(alloc, &reset_it);

    try testing.expectEqual(
        @as(usize, 10_000_000),
        cfg.@"scrollback-limit-bytes".value,
    );
    try testing.expectEqual(
        std.math.maxInt(usize),
        cfg.@"scrollback-limit-lines".value,
    );
}

test "clipboard write limit" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    try testing.expectEqual(
        @as(usize, 64 * 1024 * 1024),
        cfg.@"clipboard-write-limit-bytes".value,
    );

    var it: TestIterator = .{ .data = &.{
        "--clipboard-write-limit-bytes=1234",
    } };
    try cfg.loadIter(alloc, &it);

    try testing.expectEqual(
        @as(usize, 1234),
        cfg.@"clipboard-write-limit-bytes".value,
    );

    var unlimited_it: TestIterator = .{ .data = &.{
        "--clipboard-write-limit-bytes=unlimited",
    } };
    try cfg.loadIter(alloc, &unlimited_it);

    try testing.expectEqual(
        std.math.maxInt(usize),
        cfg.@"clipboard-write-limit-bytes".value,
    );
}

test "compatibility: scrollback-limit renamed to bytes" {
    const testing = std.testing;
    const alloc = testing.allocator;

    var cfg = try Config.default(alloc);
    defer cfg.deinit();
    var it: TestIterator = .{ .data = &.{
        "--scrollback-limit=1234",
    } };
    try cfg.loadIter(alloc, &it);

    try testing.expectEqual(
        @as(usize, 1234),
        cfg.@"scrollback-limit-bytes".value,
    );

    var unlimited_it: TestIterator = .{ .data = &.{
        "--scrollback-limit=unlimited",
    } };
    try cfg.loadIter(alloc, &unlimited_it);

    try testing.expectEqual(
        std.math.maxInt(usize),
        cfg.@"scrollback-limit-bytes".value,
    );
}

test "compatibility: gtk-single-instance desktop" {
    const testing = std.testing;
    const alloc = testing.allocator;

    {
        var cfg = try Config.default(alloc);
        defer cfg.deinit();
        var it: TestIterator = .{ .data = &.{
            "--gtk-single-instance=desktop",
        } };
        try cfg.loadIter(alloc, &it);

        // We need to test this BEFORE finalize, because finalize will
        // convert our detect to a real value.
        try testing.expectEqual(
            GtkSingleInstance.detect,
            cfg.@"gtk-single-instance",
        );
        try testing.expectEqual(
            GtkSingleInstance.detect,
            cfg.@"single-instance",
        );
    }
}

test "compatibility: removed cursor-invert-fg-bg" {
    const testing = std.testing;
    const alloc = testing.allocator;

    {
        var cfg = try Config.default(alloc);
        defer cfg.deinit();
        var it: TestIterator = .{ .data = &.{
            "--cursor-invert-fg-bg",
        } };
        try cfg.loadIter(alloc, &it);
        try cfg.finalize();

        try testing.expectEqual(
            TerminalColor.@"cell-foreground",
            cfg.@"cursor-color",
        );
        try testing.expectEqual(
            TerminalColor.@"cell-background",
            cfg.@"cursor-text",
        );
    }
}

test "compatibility: removed selection-invert-fg-bg" {
    const testing = std.testing;
    const alloc = testing.allocator;

    {
        var cfg = try Config.default(alloc);
        defer cfg.deinit();
        var it: TestIterator = .{ .data = &.{
            "--selection-invert-fg-bg",
        } };
        try cfg.loadIter(alloc, &it);
        try cfg.finalize();

        try testing.expectEqual(
            TerminalColor.@"cell-background",
            cfg.@"selection-foreground",
        );
        try testing.expectEqual(
            TerminalColor.@"cell-foreground",
            cfg.@"selection-background",
        );
    }
}

test "compatibility: accent-follow-system still loads without a diagnostic" {
    const testing = std.testing;
    const alloc = testing.allocator;

    for ([_][]const u8{ "--accent-follow-system=false", "--accent-follow-system=true", "--accent-follow-system" }) |arg| {
        var cfg = try Config.default(alloc);
        defer cfg.deinit();
        var it: TestIterator = .{ .data = &.{arg} };
        try cfg.loadIter(alloc, &it);
        try cfg.finalize();
        try testing.expect(cfg._diagnostics.empty());
    }
}

test "compatibility: removed bold-is-bright" {
    const testing = std.testing;
    const alloc = testing.allocator;

    {
        var cfg = try Config.default(alloc);
        defer cfg.deinit();
        var it: TestIterator = .{ .data = &.{
            "--bold-is-bright",
        } };
        try cfg.loadIter(alloc, &it);
        try cfg.finalize();

        try testing.expectEqual(
            BoldColor.bright,
            cfg.@"bold-color",
        );
    }
}
