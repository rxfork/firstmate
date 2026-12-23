function __firstmate_use_subcommand --description 'Test whether Firstmate still needs a subcommand'
    set --local tokens (commandline --tokens-expanded --current-process --cut-at-cursor)
    argparse --ignore-unknown 'vessel=' -- $tokens[2..-1] 2>/dev/null
    for token in $argv
        if not string match --quiet -- '-*' "$token"
            return 1
        end
    end
    return 0
end

complete --command firstmate --no-files

complete \
    --command firstmate \
    --keep-order \
    --condition '__firstmate_use_subcommand
        or __fish_seen_subcommand_from launch station spyglass helm aheadfull allstop sail scuttle' \
    --arguments '(__fish_complete_directories)' \
    --description Directory

complete \
    --command firstmate \
    --long-option vessel \
    --exclusive \
    --arguments '(command firstmate completion vessels (commandline --tokens-expanded --current-process --cut-at-cursor)[2..-1])' \
    --description 'Select vessel (station defaults to all; otherwise flagship)'

complete \
    --command firstmate \
    --condition '__fish_seen_subcommand_from sail' \
    --long-option to \
    --require-parameter \
    --description 'Destination harbor'

complete \
    --command firstmate \
    --condition '__fish_seen_subcommand_from sail' \
    --long-option from \
    --require-parameter \
    --description 'Source harbor'

complete \
    --command firstmate \
    --condition '__fish_seen_subcommand_from sail' \
    --long-option cancel \
    --description 'Cancel an unfinished sail and keep the vessel at its source'

complete \
    --command firstmate \
    --short-option h \
    --long-option help \
    --description 'Show usage'

complete \
    --command firstmate \
    --keep-order \
    --condition __firstmate_use_subcommand \
    --arguments spyglass \
    --description 'Attach to the vessel tmux server read-only'

complete \
    --command firstmate \
    --keep-order \
    --condition __firstmate_use_subcommand \
    --arguments helm \
    --description 'Work directly in a Pi worker; /yield returns it to Firstmate'

complete --command firstmate --condition __firstmate_use_subcommand --arguments tools --description 'Install or refresh the locked tools'
complete --command firstmate --condition __firstmate_use_subcommand --arguments init --description 'Print shell initialization'
complete --command firstmate --condition __firstmate_use_subcommand --arguments completion --description 'Print shell completions'
complete --command firstmate --condition '__fish_seen_subcommand_from init completion' --arguments fish
complete --command firstmate --condition '__fish_seen_subcommand_from tools' --long-option if-missing --description 'Skip installed tools'

# Fish displays later keep-order groups first, ahead of directory candidates.
complete \
    --command firstmate \
    --keep-order \
    --condition __firstmate_use_subcommand \
    --arguments aheadfull \
    --description 'Resume after allstop and ask the captain to bring everything back up'

complete \
    --command firstmate \
    --keep-order \
    --condition __firstmate_use_subcommand \
    --arguments allstop \
    --description 'Stop local vessel processes without sailing or deleting work'

complete \
    --command firstmate \
    --keep-order \
    --condition __firstmate_use_subcommand \
    --arguments scuttle \
    --description 'Confirm permanent deletion of the selected local vessel'

complete \
    --command firstmate \
    --keep-order \
    --condition __firstmate_use_subcommand \
    --arguments sail \
    --description 'Sail the selected vessel'

complete \
    --command firstmate \
    --keep-order \
    --condition __firstmate_use_subcommand \
    --arguments station \
    --description 'Jump to a local work station'

complete \
    --command firstmate \
    --keep-order \
    --condition __firstmate_use_subcommand \
    --arguments launch \
    --description 'Start or resume the captain (default)'
