function firstmate
    set --local index 1
    switch "$argv[1]"
        case --vessel
            set index 3
        case '--vessel=*'
            set index 2
    end
    if test "$argv[$index]" != station; or contains -- --help $argv; or contains -- -h $argv
        command firstmate $argv
        return "$status"
    end

    set --local target (command firstmate $argv)
    or return "$status"
    # zoxide checks this exclusion when its PWD hook runs.
    set --local --export _ZO_EXCLUDE_DIRS '*'
    builtin cd -- "$target"
end
