#include "xcselect_private.h"

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <stdio.h>
#include <unistd.h>

#define HOMEBREW "/opt/homebrew"

typedef struct {
    const char *name;
    const char *target;
} command;

typedef struct {
    const char *name;
    const char *formula;

    enum { BREW_ONLY, BREW_FIRST, XCODE_FIRST } order;

    const command *commands;
} group;

static const group groups[] = {
#include "groups.inc"
};

static bool brew_tool(const char *formula, const char *name, char path[PATH_MAX]) {
    static const char *const directories[] = {"bin", "libexec/bin", "libexec/git-core"};
    for (size_t i = 0; i < sizeof(directories) / sizeof(*directories); i++) {
        snprintf(path, PATH_MAX, HOMEBREW "/opt/%s/%s/%s", formula, directories[i], name);
        if (!access(path, X_OK)) {
            return true;
        }
    }
    return false;
}

static bool newer(const char *a, const char *b) {
    if (!*b) {
        return true;
    }
    a = strchr(a, '@') + 1;
    b = strchr(b, '@') + 1;
    for (;;) {
        char *ae, *be;
        unsigned long x = strtoul(a, &ae, 10), y = strtoul(b, &be, 10);
        if (x != y || !*ae || !*be) {
            return x != y ? x > y : *ae != 0;
        }
        a = ae + 1;
        b = be + 1;
    }
}

typedef struct {
    char preferred[NAME_MAX + 1];
    char active[NAME_MAX + 1];
    bool listing;
} selection;

static bool consider(selection *s, const char *provider) {
    if (s->listing) {
        printf("\t%s", provider);
    }
    if (!s->active[0] && (!s->preferred[0] || !strcmp(provider, s->preferred))) {
        strlcpy(s->active, provider, sizeof(s->active));
    }
    return s->active[0] && !s->listing;
}

static bool consider_brew(const group *g, selection *s) {
    char path[PATH_MAX];
    const char *tool = g->commands[0].target;
    if (brew_tool(g->formula, tool, path) && consider(s, g->formula)) {
        return true;
    }
    char base[NAME_MAX + 1];
    strlcpy(base, g->formula, sizeof(base));
    char *version = strchr(base, '@');
    if (version) {
        *version = 0;
        if (brew_tool(base, tool, path) && consider(s, base)) {
            return true;
        }
    }
    DIR *cellar = opendir(HOMEBREW "/Cellar");
    if (!cellar) {
        return false;
    }
    size_t length = strlen(base);
    char best[NAME_MAX + 1] = "";
    for (struct dirent *entry; (entry = readdir(cellar));) {
        const char *name = entry->d_name;
        if (strncmp(name, base, length) || name[length] != '@' || !strcmp(name, g->formula) || !name[length + 1] ||
            name[length + 1 + strspn(name + length + 1, "0123456789.")] || !brew_tool(name, tool, path)) {
            continue;
        }
        if (s->listing) {
            printf("\t%s", name);
        }
        if (s->preferred[0] ? !strcmp(name, s->preferred) : newer(name, best)) {
            strlcpy(best, name, sizeof(best));
        }
    }
    closedir(cellar);
    if (!s->active[0] && best[0]) {
        strlcpy(s->active, best, sizeof(s->active));
    }
    return s->active[0] && !s->listing;
}

static void resolve(const group *g, selection *s) {
    char path[PATH_MAX];
    snprintf(path, sizeof(path), "/var/select/%s", g->name);
    int fd = open(path, O_RDONLY | O_CLOEXEC);
    if (fd >= 0) {
        ssize_t n = read(fd, s->preferred, sizeof(s->preferred) - 1);
        close(fd);
        if (n < 0) {
            perror(path);
            exit(1);
        }
        s->preferred[n] = 0;
    } else if (errno != ENOENT) {
        perror(path);
        exit(1);
    }
    if (s->listing) {
        printf("%s\t%s\t%s", g->name, g->formula, s->preferred[0] ? s->preferred : "auto");
    }
    if (g->order != XCODE_FIRST && consider_brew(g, s)) {
        return;
    }
    bool environment, clt, automatic;
    if (g->order != BREW_ONLY && xcselect_get_developer_dir_path(path, sizeof(path), &environment, &clt, &automatic) &&
        consider(s, "xcode")) {
        return;
    }
    if (g->order == XCODE_FIRST) {
        consider_brew(g, s);
    }
}

int main(int argc, char **argv) {
    const char *name = executable_name();
    bool listing = !strcmp(name, "tool-select");
    for (size_t i = 0; i < sizeof(groups) / sizeof(*groups); ++i) {
        const group *g = &groups[i];
        selection s = {.listing = listing};
        if (listing) {
            resolve(g, &s);
            printf("\t%s\n", s.active[0] ? s.active : "-");
            continue;
        }
        for (const command *cmd = g->commands; cmd->name; cmd++) {
            if (strcmp(name, cmd->name)) {
                continue;
            }
            resolve(g, &s);
            if (!strcmp(s.active, "xcode")) {
                xcselect_invoke_xcrun(cmd->target, argc - 1, argv + 1, false);
            }
            if (!s.active[0]) {
                if (s.preferred[0]) {
                    fprintf(stderr, "%s: selected provider '%s' is unavailable. Run 'swipterm select %s auto'.\n", name,
                            s.preferred, g->name);
                } else {
                    fprintf(stderr, "%s: not installed. Run 'brew install %s'.\n", name, g->formula);
                    request_install(g->name, name);
                }
                return 127;
            }
            char path[PATH_MAX];
            if (!brew_tool(s.active, cmd->target, path)) {
                fprintf(stderr, "%s: unavailable in %s. Run 'swipterm select %s'.\n", name, s.active, g->name);
                return 127;
            }
            argv[0] = path;
            execv(path, argv);
            perror(path);
            return 126;
        }
    }
    return listing ? 0 : 127;
}
