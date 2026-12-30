(function (definitions, target) {
    "use strict";
    const run = eval, all = {}, evaluating = new Set();
    const attributes = ["selected", "enabled", "visible", "customLocation"];

    // The script of an attribute sees the state from before it, also for its own choice.
    function evaluate(choice, expression) {
        const outer = my.choice;
        my.choice = choice;
        try {
            return run(expression);
        } catch (error) {
            system.log(String(error));
            return undefined;
        } finally {
            my.choice = outer;
        }
    }

    function add(definition) {
        const choice = {id: definition.id, title: definition.title, packages: definition.packages};
        const state = {};
        for (const name of attributes) {
            const start = definition["start_" + name], expression = definition[name];
            Object.defineProperty(choice, name, {
                enumerable: true,
                get() {
                    const key = definition.id + "/" + name;
                    if (evaluating.has(key)) {
                        return state[name];
                    }
                    evaluating.add(key);
                    try {
                        if (!(name in state)) {
                            state[name] = name !== "customLocation";
                            if (start !== undefined) {
                                state[name] = evaluate(choice, start);
                            } else if (name === "customLocation") {
                                state[name] = undefined;
                            }
                        }
                        // The location is no script.
                        if (name === "customLocation") {
                            return state[name] === undefined ? expression : state[name];
                        }
                        return Boolean(expression === undefined ? state[name] : evaluate(choice, expression));
                    } finally {
                        evaluating.delete(key);
                    }
                },
                set(value) {
                    state[name] = value;
                },
            });
        }
        all[definition.id] = choice;
    }

    globalThis.my = {target: target, result: {}};
    globalThis.choices = all;
    definitions.forEach(add);
    return {
        get: (id, name) => all[id][name],
        set: (id, name, value) => { all[id][name] = value; },
        check(expression) {
            my.result = {};
            let passed;
            try {
                passed = run(expression);
            } catch (error) {
                return String(error);
            }
            // A warning does not keep from installing.
            return passed || my.result.type === "Warn" ? null : String(my.result.message || my.result.title || "");
        },
    };
})
