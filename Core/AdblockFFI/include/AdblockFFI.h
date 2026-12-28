#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// Borrowed UTF-8, not null-terminated. Null bytes are an empty text.
typedef struct {
    const uint8_t *bytes;
    size_t length;
} XenonText;

// The rules of the filters that the same sources declare, as JSON arrays WebKit compiles.
typedef struct {
    const size_t *owners;
    size_t owner_count;
    const XenonText *lists;
    size_t list_count;
    // The sources whose exceptions the lists apply, which can be other sources than the owners.
    const size_t *exception_sources;
    size_t exception_source_count;
    // Filters left out, including exceptions over the limit. On batch failure, all input lines.
    size_t skipped;
    // Discard any previous groups. This empty group reports all sources and their skipped lines.
    bool failed;
    // This owner's exceptions exceeded the shared budget. Do not install partial protection.
    bool exceptions_truncated;
} XenonRuleLists;

// Calls receive once per group before it returns, or never when a source is not UTF-8. What receive
// is given is freed when receive returns.
void xenon_convert_filters(const XenonText *sources, size_t count, size_t limit, void *context,
                           void (*receive)(void *context, XenonRuleLists group));

// A list's removeparam rules. Null when it has none that work.
typedef struct XenonLinkRules XenonLinkRules;

XenonLinkRules *xenon_link_rules(const uint8_t *text, size_t length);
// One parameter name per line, or "*" for all of them. Null for none.
char *xenon_link_parameters(const XenonLinkRules *rules, const uint8_t *url, size_t length, bool exempt);
void xenon_free_parameters(char *names);
void xenon_free_link_rules(XenonLinkRules *rules);
