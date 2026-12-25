use adblock::content_blocking::{CbResourceType, CbRule, CbType, ignore_previous_fp_documents};
use adblock::lists::parse_filter;
use adblock::request::Request;
use adblock::{Engine, FilterSet};
use serde_json::{Value, json};
use std::collections::HashSet;
use std::ffi::{CString, c_char};
use std::panic::{self, AssertUnwindSafe};
use std::{ptr, slice, str};

#[repr(C)]
#[derive(Default)]
pub struct XenonRules {
    blocks: *mut c_char,
    exceptions: *mut c_char,
    hides: *mut c_char,
    skipped: usize,
}

// WebKit now distinguishes fetch, ping and websocket loads, and can scope a
// document rule to child frames without exempting first-party frames.
const SUBRESOURCES: [&str; 10] = [
    "image",
    "style-sheet",
    "script",
    "font",
    "media",
    "svg-document",
    "ping",
    "fetch",
    "websocket",
    "other",
];

fn webkit_rule(mut rule: CbRule, source: &str, excluded: &[&str]) -> Option<Value> {
    let trigger = &mut rule.trigger;
    if rule.action.typ == CbType::CssDisplayNone {
        // A bare domain in a WebKit cosmetic trigger misses its subdomains.
        for name in trigger
            .if_domain
            .iter_mut()
            .chain(&mut trigger.unless_domain)
            .flatten()
        {
            if !name.starts_with('*') {
                name.insert(0, '*');
            }
        }
        if let Some(selector) = &mut rule.action.selector
            && let Some(compound) = selector.strip_suffix(" ~ *")
            // `:has` cannot nest. Leaving any other unusual selector alone is only slower.
            && !compound.contains([' ', '\t', ',', '>', '+', '~'])
            && !compound.contains(":has")
        {
            // WebKit walks back through every earlier sibling to test `X ~ *`. Asking whether the
            // parent holds an `X` first fails at once on almost every page. The one place this
            // no longer matches is directly under a shadow root, which has no parent element.
            *selector = format!(":is(:has(> {compound}) > *):is({selector})");
        }
    } else {
        // Brave escapes internal separators as literal carets and drops the
        // final one. A path can also end where the last separator would match.
        const SEPARATOR: &str = "[^a-zA-Z0-9_.%-]";
        let pattern = source.trim_start_matches("@@").split('$').next()?;
        let url = &mut trigger.url_filter;
        *url = url.replacen(r"^[^:]+:(//)?", "^[a-z-]+://", 1);
        if url.contains(r"\^") {
            *url = url.replace(r"\^", SEPARATOR);
        }
        if pattern.ends_with('^') {
            if pattern.starts_with("||") && !pattern.contains('/') {
                url.push_str(SEPARATOR);
            } else {
                url.push_str(&format!("({SEPARATOR}.*)?$"));
            }
        }
    }
    let mut value = serde_json::to_value(&rule).ok()?;
    if !excluded.is_empty() {
        value["trigger"]["resource-type"] = json!(
            SUBRESOURCES
                .iter()
                .filter(|kind| !excluded.contains(kind))
                .collect::<Vec<_>>()
        );
    } else if let Some(types) = value["trigger"]
        .get_mut("resource-type")
        .and_then(Value::as_array_mut)
    {
        for kind in types.iter_mut() {
            if kind == "raw" {
                *kind = json!("fetch");
            }
        }
        types.sort_unstable_by(|a, b| a.as_str().cmp(&b.as_str()));
        if types.len() == 1 && types[0] == "document" {
            value["trigger"]["load-context"] = json!(["child-frame"]);
        }
    } else if rule.action.typ == CbType::Block {
        value["trigger"]["resource-type"] = json!(SUBRESOURCES);
    } else if rule.action.typ == CbType::CssDisplayNone && rule.trigger.if_domain.is_some() {
        // Without a type, WebKit checks every site's hides again for each image and script. Documents
        // include frames. Hides for all sites keep every type, or they miss blank frames.
        value["trigger"]["resource-type"] = json!(["document"]);
    }
    Some(value)
}

fn write_rule(buffer: &mut Vec<u8>, rule: CbRule, source: &str, excluded: &[&str]) -> Option<()> {
    serde_json::to_writer(&mut *buffer, &webkit_rule(rule, source, excluded)?).ok()?;
    buffer.push(b'\n');
    Some(())
}

// Only expand a pure exclusion. With an explicit positive type, Brave's
// selection is authoritative (e.g. image,~script must stay image-only).
fn excluded_resources(source: &str) -> Vec<&str> {
    let mut excluded = Vec::new();
    if let Some((_, options)) = source.split_once('$') {
        for option in options.split(',') {
            if option.contains('=')
                || matches!(
                    option.trim_start_matches('~'),
                    "1p" | "3p" | "first-party" | "third-party" | "match-case" | "important"
                )
            {
                continue;
            }
            match option.strip_prefix('~') {
                Some(kind) if SUBRESOURCES.contains(&kind) => excluded.push(kind),
                _ => return Vec::new(),
            }
        }
    }
    excluded
}

// Brave drops a site it cannot express, such as `shop.*` or a regex, and keeps the rest of the
// filter. With no named site left, the rule would reach every site the filter does not exclude.
fn loses_site(rule: &CbRule, source: &str) -> bool {
    let trigger = &rule.trigger;
    if trigger.if_domain.is_some() {
        return false;
    }
    let listed = if rule.action.typ == CbType::CssDisplayNone {
        source.split('#').next().unwrap_or_default().split(',')
    } else {
        let options = source.rsplit_once('$').map_or("", |parts| parts.1);
        let sites = options.split_once("domain=").map_or("", |parts| parts.1);
        sites.split(',').next().unwrap_or_default().split('|')
    };
    listed.filter(|site| !site.is_empty()).count() != trigger.unless_domain.iter().flatten().count()
}

fn convert(text: &str) -> Option<XenonRules> {
    let mut skipped = text.lines().count();
    let (mut blocks, mut exceptions, mut hides) = (Vec::new(), Vec::new(), Vec::new());
    let guard = ignore_previous_fp_documents();
    // badfilter cancels another line. Let Brave resolve those pairs together
    // before associating each remaining source with its individual output.
    let active;
    let lines = if text.contains("badfilter") {
        let mut set = FilterSet::new(true);
        set.add_filter_list(text.to_owned(), Default::default());
        active = set.into_content_blocking().ok()?.1.join("\n");
        active.lines()
    } else {
        text.lines()
    };
    for line in lines {
        // Do not turn unhide rules into extra hides or procedural syntax into CSS.
        if line.len() < 3 || !line.is_ascii() || line.contains("#@#") || line.contains("#?#") {
            continue;
        }
        // The bulk API moves exceptions to the end and may emit two rules
        // per filter, so its list of sources cannot be zipped with the output.
        let mut set = FilterSet::new(true);
        set.add_filter_list(line.to_owned(), Default::default());
        let (mut rules, used) = set.into_content_blocking().ok()?;
        if rules.last() == Some(&guard) {
            rules.pop();
        }
        let Some(source) = used.first() else { continue };
        // WebKit has no empty resource type or entity-domain wildcard.
        if rules.iter().any(|r| {
            let t = &r.trigger;
            loses_site(r, source)
                || t.resource_type
                    .as_ref()
                    .is_some_and(|types| types.is_empty())
                || t.if_domain
                    .iter()
                    .chain(&t.unless_domain)
                    .flatten()
                    .any(|name| name.ends_with(".*"))
        }) {
            continue;
        }

        let excluded = excluded_resources(source);
        if !excluded.is_empty() {
            // A negative-only list covers subresources. Discard the additional
            // document trigger Brave uses to approximate frame handling.
            rules.truncate(1);
        }
        for mut rule in rules {
            let buffer = match rule.action.typ {
                CbType::IgnorePreviousRules => &mut exceptions,
                CbType::CssDisplayNone => &mut hides,
                _ => &mut blocks,
            };
            // A party-specific mixed rule needs separate frame scoping.
            if let Some(types) = &mut rule.trigger.resource_type
                && types.len() > 1
                && types.remove(&CbResourceType::Document)
                && excluded.is_empty()
            {
                let mut frame = rule.clone();
                frame.trigger.resource_type = Some([CbResourceType::Document].into());
                write_rule(buffer, frame, source, &[])?;
            }
            write_rule(buffer, rule, source, &excluded)?;
        }
        skipped -= 1;
    }
    let [blocks, exceptions, hides] =
        [blocks, exceptions, hides].map(|bytes| CString::new(bytes).unwrap());
    Some(XenonRules {
        blocks: blocks.into_raw(),
        exceptions: exceptions.into_raw(),
        hides: hides.into_raw(),
        skipped,
    })
}

/// # Safety
/// The input must remain readable for `length` bytes through this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn xenon_convert_filters(text: *const u8, length: usize) -> XenonRules {
    if text.is_null() {
        return XenonRules::default();
    }
    // A malformed downloaded list must never unwind through Swift.
    panic::catch_unwind(|| {
        let bytes = unsafe { slice::from_raw_parts(text, length) };
        convert(str::from_utf8(bytes).ok()?)
    })
    .ok()
    .flatten()
    .unwrap_or_default()
}

/// # Safety
/// Pass the unmodified result of xenon_convert_filters exactly once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn xenon_free_rules(rules: XenonRules) {
    for list in [rules.blocks, rules.exceptions, rules.hides] {
        if !list.is_null() {
            drop(unsafe { CString::from_raw(list) });
        }
    }
}

/// A list's `removeparam` rules and its exceptions, which adblock-rust refuses to parse.
pub struct XenonLinkRules {
    rules: Engine,
    exceptions: Engine,
}

const _: () = {
    const fn shared<T: Send + Sync>() {}
    shared::<XenonLinkRules>();
};

fn engine(list: String) -> Engine {
    let mut set = FilterSet::new(false);
    set.add_filter_list(list, Default::default());
    Engine::new_with_filter_set(set)
}

fn link_rules(text: &str) -> Option<XenonLinkRules> {
    let (mut rules, mut exceptions) = (String::new(), String::new());
    for line in text.lines().map(str::trim) {
        if line.starts_with('!') || !line.contains("removeparam") {
            continue;
        }
        let Some(exception) = line.strip_prefix("@@") else {
            if parse_filter(line, false, Default::default()).is_ok() {
                rules.push_str(line);
                rules.push('\n');
            }
            continue;
        };
        // An exception exempts what the same rule without its @@ would remove. One that names no
        // parameter exempts the page, so match it as a rule for the page itself.
        let Some((pattern, options)) = exception.rsplit_once('$') else {
            continue;
        };
        let options = options.split(',').map(|option| match option {
            "removeparam" => "document",
            _ => option,
        });
        exceptions.push_str(pattern);
        exceptions.push('$');
        exceptions.push_str(&options.collect::<Vec<_>>().join(","));
        exceptions.push('\n');
    }
    (!rules.is_empty()).then(|| XenonLinkRules {
        rules: engine(rules),
        exceptions: engine(exceptions),
    })
}

/// Names of the parameters `engine` removes from a page's address, or `*` when it matches the page.
fn parameters(engine: &Engine, url: &str) -> Option<String> {
    fn names(url: &str) -> HashSet<&str> {
        let url = url.split('#').next().unwrap_or_default();
        let query = url.split_once('?').map_or("", |parts| parts.1);
        // adblock-rust leaves a parameter without a value alone.
        query
            .split('&')
            .filter_map(|field| field.split_once('='))
            .filter(|(_, value)| !value.is_empty())
            .map(|(name, _)| name)
            .collect()
    }
    let result = engine.check_network_request(&Request::new(url, url, "document", "GET").ok()?);
    if result.filter.is_some() {
        return Some("*".to_owned());
    }
    let rewritten = result.rewritten_url?;
    let removed: Vec<_> = names(url).difference(&names(&rewritten)).copied().collect();
    Some(removed.join("\n"))
}

/// Null when the text has no usable `removeparam` rule.
///
/// # Safety
/// The input must remain readable for `length` bytes through this call.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn xenon_link_rules(text: *const u8, length: usize) -> *mut XenonLinkRules {
    if text.is_null() {
        return ptr::null_mut();
    }
    panic::catch_unwind(|| {
        let bytes = unsafe { slice::from_raw_parts(text, length) };
        link_rules(str::from_utf8(bytes).ok()?)
    })
    .ok()
    .flatten()
    .map_or(ptr::null_mut(), |rules| Box::into_raw(Box::new(rules)))
}

/// # Safety
/// `rules` must come from xenon_link_rules and `url` must remain readable for `length` bytes.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn xenon_link_parameters(
    rules: *const XenonLinkRules,
    url: *const u8,
    length: usize,
    exempt: bool,
) -> *mut c_char {
    if rules.is_null() || url.is_null() {
        return ptr::null_mut();
    }
    panic::catch_unwind(AssertUnwindSafe(|| {
        let rules = unsafe { &*rules };
        let url = str::from_utf8(unsafe { slice::from_raw_parts(url, length) }).ok()?;
        let engine = if exempt {
            &rules.exceptions
        } else {
            &rules.rules
        };
        CString::new(parameters(engine, url)?).ok()
    }))
    .ok()
    .flatten()
    .map_or(ptr::null_mut(), CString::into_raw)
}

/// # Safety
/// Pass a result of xenon_link_parameters at most once.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn xenon_free_parameters(names: *mut c_char) {
    if !names.is_null() {
        drop(unsafe { CString::from_raw(names) });
    }
}

/// # Safety
/// Pass a result of xenon_link_rules at most once, with no call still using it.
#[unsafe(no_mangle)]
pub unsafe extern "C" fn xenon_free_link_rules(rules: *mut XenonLinkRules) {
    if !rules.is_null() {
        drop(unsafe { Box::from_raw(rules) });
    }
}

// What the filters become is checked through Swift in FilterListTests and PrivacyTests. These tests
// hold what Swift cannot see: hostile input, what each null means, and who frees the memory.
#[cfg(test)]
mod tests {
    use super::*;
    use std::alloc::{GlobalAlloc, Layout, System};
    use std::cell::Cell;
    use std::ffi::CStr;

    /// Counts the bytes this thread holds, so a result that is not fully freed shows up.
    struct Counting;

    thread_local! {
        static HELD: Cell<isize> = const { Cell::new(0) };
    }

    unsafe impl GlobalAlloc for Counting {
        unsafe fn alloc(&self, layout: Layout) -> *mut u8 {
            HELD.set(HELD.get() + layout.size() as isize);
            unsafe { System.alloc(layout) }
        }

        unsafe fn dealloc(&self, block: *mut u8, layout: Layout) {
            HELD.set(HELD.get() - layout.size() as isize);
            unsafe { System.dealloc(block, layout) }
        }
    }

    #[global_allocator]
    static ALLOCATOR: Counting = Counting;

    const INVALID_UTF8: &[u8] = b"||ads.example^\n$removeparam=clid\n\xff";

    fn text(string: *const c_char) -> Option<String> {
        let string = (!string.is_null()).then(|| unsafe { CStr::from_ptr(string) })?;
        Some(string.to_str().unwrap().to_owned())
    }

    /// The blocks, exceptions and hides, each null as None, and the number of skipped lines.
    fn converted(list: &[u8]) -> ([Option<String>; 3], usize) {
        let rules = unsafe { xenon_convert_filters(list.as_ptr(), list.len()) };
        let copy = [rules.blocks, rules.exceptions, rules.hides].map(|list| text(list));
        let skipped = rules.skipped;
        unsafe { xenon_free_rules(rules) };
        (copy, skipped)
    }

    /// The address patterns of the blocks in `list`, and the number of skipped lines.
    fn blocked(list: &str) -> (Vec<String>, usize) {
        let ([blocks, ..], skipped) = converted(list.as_bytes());
        let pattern = |rule: &str| {
            let rule: Value = serde_json::from_str(rule).unwrap();
            rule["trigger"]["url-filter"].as_str().unwrap().to_owned()
        };
        (blocks.unwrap().lines().map(pattern).collect(), skipped)
    }

    fn with_link_rules<T>(list: &str, body: impl FnOnce(*const XenonLinkRules) -> T) -> T {
        let rules = unsafe { xenon_link_rules(list.as_ptr(), list.len()) };
        assert!(!rules.is_null());
        let result = body(rules);
        unsafe { xenon_free_link_rules(rules) };
        result
    }

    fn removed(rules: *const XenonLinkRules, url: &[u8], exempt: bool) -> Option<String> {
        let names = unsafe { xenon_link_parameters(rules, url.as_ptr(), url.len(), exempt) };
        let copy = text(names);
        unsafe { xenon_free_parameters(names) };
        copy
    }

    #[test]
    fn null_input_is_never_read_and_null_results_can_be_freed() {
        // The length is a lie on purpose: reading even one byte would crash.
        let rules = unsafe { xenon_convert_filters(ptr::null(), 8) };
        assert!(rules.blocks.is_null() && rules.exceptions.is_null() && rules.hides.is_null());
        assert_eq!(rules.skipped, 0);
        unsafe { xenon_free_rules(rules) };

        let links = unsafe { xenon_link_rules(ptr::null(), 8) };
        assert!(links.is_null());
        unsafe { xenon_free_link_rules(links) };

        assert_eq!(
            removed(ptr::null(), b"https://a.example/?clid=1", false),
            None
        );
        with_link_rules("$removeparam=clid", |rules| {
            let names = unsafe { xenon_link_parameters(rules, ptr::null(), 8, false) };
            assert!(names.is_null());
            unsafe { xenon_free_parameters(names) };
        });
    }

    #[test]
    fn invalid_utf8_refuses_the_whole_input() {
        assert_eq!(converted(INVALID_UTF8), ([None, None, None], 0));
        assert!(unsafe { xenon_link_rules(INVALID_UTF8.as_ptr(), INVALID_UTF8.len()) }.is_null());
        with_link_rules("$removeparam=clid", |rules| {
            assert_eq!(
                removed(rules, b"https://a.example/?clid=1&q=\xff", false),
                None
            );
            assert_eq!(
                removed(rules, b"https://a.example/?clid=1&q=2", false).as_deref(),
                Some("clid")
            );
        });
    }

    #[test]
    fn an_empty_list_converts_to_empty_strings_not_nulls() {
        let empty = || Some(String::new());
        assert_eq!(converted(b""), ([empty(), empty(), empty()], 0));
        assert!(unsafe { xenon_link_rules(b"".as_ptr(), 0) }.is_null());
    }

    #[test]
    fn malformed_lines_are_counted_and_leave_the_others_working() {
        let list = "||ads.example^$nosuchoption\n##\n||\0^\n@@\n$$$\n||kept.example^";
        // The null byte reaches WebKit escaped, so it cannot cut off the filters after it.
        let blocks = [
            "^[a-z-]+://([^/]+\\.)?\0[^a-zA-Z0-9_.%-]",
            "^[a-z-]+://([^/]+\\.)?kept\\.example[^a-zA-Z0-9_.%-]",
        ];
        assert_eq!(blocked(list), (blocks.map(str::to_owned).to_vec(), 4));

        let list = "$removeparam=clid,nosuchoption\n@@removeparam\n$removeparam=ref";
        with_link_rules(list, |rules| {
            assert_eq!(
                removed(rules, b"https://a.example/?clid=1&ref=2", false).as_deref(),
                Some("ref")
            );
            assert_eq!(removed(rules, b"not an address", false), None);
        });
    }

    #[test]
    fn badfilter_cancels_only_the_filter_it_names() {
        let list = "||ads.example^\n||kept.example^\n||ads.example^$badfilter";
        let kept = "^[a-z-]+://([^/]+\\.)?kept\\.example[^a-zA-Z0-9_.%-]".to_owned();
        assert_eq!(blocked(list), (vec![kept], 2));

        // The same address with other options is another filter.
        let (blocks, skipped) = blocked("||ads.example^$script\n||ads.example^$badfilter");
        assert_eq!((blocks.len(), skipped), (1, 1));

        let list = b"||ads.example^\n@@||ads.example/ok^\n@@||ads.example/ok^$badfilter";
        let ([blocks, exceptions, _], skipped) = converted(list);
        assert_eq!(blocks.unwrap().lines().count(), 1);
        assert_eq!((exceptions.as_deref(), skipped), (Some(""), 2));
    }

    #[test]
    fn removed_parameters_come_one_to_a_line_and_an_exempt_page_as_a_star() {
        let list = "$removeparam=clid\n$removeparam=ref\n@@||kept.example^$removeparam=ref\n@@||archive.example^$removeparam";
        with_link_rules(list, |rules| {
            let both = removed(rules, b"https://a.example/?clid=1&q=2&ref=3", false).unwrap();
            assert_eq!(
                both.lines().collect::<HashSet<_>>(),
                HashSet::from(["clid", "ref"])
            );
            let exempt = |url: &str| removed(rules, url.as_bytes(), true);
            assert_eq!(
                exempt("https://kept.example/?clid=1&ref=3").as_deref(),
                Some("ref")
            );
            assert_eq!(
                exempt("https://archive.example/?clid=1").as_deref(),
                Some("*")
            );
            assert_eq!(exempt("https://a.example/?clid=1"), None);
        });
    }

    #[test]
    fn freeing_a_result_returns_all_its_memory() {
        let list = "||ads.example^\n@@||ads.example/ok^\n##.ad\n$removeparam=clid";
        let pass = || {
            let ([blocks, exceptions, hides], _) = converted(list.as_bytes());
            for rules in [blocks, exceptions, hides] {
                assert_ne!(rules.unwrap(), "");
            }
            with_link_rules(list, |rules| {
                assert!(removed(rules, b"https://a.example/?clid=1", false).is_some());
            });
            HELD.get()
        };
        // The first pass also fills the libraries' own caches, which stay.
        let held = pass();
        assert_eq!(pass(), held);
    }
}
