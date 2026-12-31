#include <libfyaml/libfyaml-core.h>

struct skill_event {
    int type;
    const char *text, *anchor, *tag;
    size_t length, anchor_length, tag_length, tag_offset;
    bool plain;
};

struct fy_parser *skill_yaml_create(const char *input, size_t length) {
    struct fy_parse_cfg cfg = {
        .flags = FYPCF_QUIET | FYPCF_ALLOW_DUPLICATE_KEYS | FYPCF_KEEP_STYLE |
                 FYPCF_CREATE_MARKERS | FYPCF_DEFAULT_VERSION_1_2
    };
    struct fy_parser *parser = fy_parser_create(&cfg);
    if (!parser) return NULL;
    struct fy_diag *diag = fy_parser_get_diag(parser);
    if (diag) {
        fy_diag_set_cfg(diag, &(struct fy_diag_cfg){0});
        fy_diag_unref(diag);
    }
    if (fy_parser_set_string(parser, input, length)) {
        fy_parser_destroy(parser);
        return NULL;
    }
    return parser;
}

struct fy_event *skill_yaml_next(struct fy_parser *parser, struct skill_event *out) {
    struct fy_event *event = fy_parser_parse(parser);
    if (!event) return NULL;
    *out = (struct skill_event){ .type = event->type, .tag_offset = SIZE_MAX };
    struct fy_token *anchor = event->type == FYET_ALIAS
        ? event->alias.anchor : fy_event_get_anchor_token(event);
    if (anchor) out->anchor = fy_token_get_text(anchor, &out->anchor_length);
    if (event->type == FYET_SCALAR) {
        if (event->scalar.value) {
            out->text = fy_token_get_text(event->scalar.value, &out->length);
            out->plain = fy_token_scalar_style(event->scalar.value) == FYSS_PLAIN;
        } else {
            out->plain = true;
        }
        if (event->scalar.tag) {
            const struct fy_mark *start = fy_token_start_mark(event->scalar.tag);
            if (start) out->tag_offset = start->input_pos;
            out->tag = fy_token_get_text(event->scalar.tag, &out->tag_length);
        }
    }
    return event;
}
