#pragma once
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>

// Each string holds one compact WebKit rule per line. Free the result once.
typedef struct {
    const char *blocks;
    const char *exceptions;
    const char *hides;
    size_t skipped;
} XenonRules;

XenonRules xenon_convert_filters(const uint8_t *text, size_t length);
void xenon_free_rules(XenonRules rules);

// A list's removeparam rules. Null when it has none that work.
typedef struct XenonLinkRules XenonLinkRules;

XenonLinkRules *xenon_link_rules(const uint8_t *text, size_t length);
// One parameter name per line, or "*" for all of them. Null for none.
char *xenon_link_parameters(const XenonLinkRules *rules, const uint8_t *url, size_t length, bool exempt);
void xenon_free_parameters(char *names);
void xenon_free_link_rules(XenonLinkRules *rules);
