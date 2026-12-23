function __firstmate_registry_read --argument-names entry
    test -f "$entry"; or return 1
    set --local anchor
    set --local vessel
    while read --local line
        switch "$line"
            case '' '#*'
                continue
            case 'FM_ANCHOR=*'
                not set --query anchor[1]; or return 1
                set anchor (string replace -- FM_ANCHOR= '' "$line")
                test -n "$anchor"; or return 1
            case 'FM_VESSEL=*'
                not set --query vessel[1]; or return 1
                set vessel (string replace -- FM_VESSEL= '' "$line")
                test -n "$vessel"; or return 1
            case '*'
                return 1
        end
    end <"$entry"

    string match --quiet --regex '^/[^"\x27\x5c\r\n]*$' -- "$anchor"; or return 1
    test "$anchor" = (string trim -- "$anchor"); or return 1
    string match --quiet --regex '^[a-z0-9][a-z0-9_-]{0,63}$' -- "$vessel"; or return 1
    printf '%s\n' "$anchor" "$vessel"
end
