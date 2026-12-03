if exists('g:loaded_codex') || !has('job') || !has('channel')
    finish
endif
let g:loaded_codex = 1
let s:run = {}

" Read one shell-style option token; the remaining prompt is never tokenized.
function! s:word(text) abort
    let word = ''
    let quote = ''
    let started = 0
    let chars = split(a:text, '\zs')
    let i = 0
    while i < len(chars)
        let c = chars[i]
        if !has('win32') && c ==# '\' && i + 1 < len(chars)
                    \ && (chars[i + 1] ==# quote || (empty(quote) && chars[i + 1] =~# '[[:space:]"''\\]'))
            let i += 1
            let word .= chars[i]
            let started = 1
        elseif !empty(quote)
            if c ==# quote
                let quote = ''
            else
                let word .= c
            endif
        elseif c ==# '"' || c ==# "'"
            let quote = c
            let started = 1
        elseif c =~# '\s'
            if started
                return [word, strcharpart(a:text, i + 1)]
            endif
        else
            let word .= c
            let started = 1
        endif
        let i += 1
    endwhile
    if !empty(quote)
        throw 'Codex: unclosed quote'
    endif
    return [word, '']
endfunction

function! s:argv(text, defaults) abort
    let rest = trim(a:text)
    let args = []
    if rest =~# '^-'
        " An unquoted -- separates options from the free-form prompt.
        while !empty(rest) && rest !~# '^--\%(\s\|$\)'
            let [word, rest] = s:word(rest)
            call add(args, word)
            let rest = substitute(rest, '^\s\+', '', '')
        endwhile
        if empty(rest)
            throw 'Codex: use -- to separate options from the prompt'
        endif
        let rest = substitute(strpart(rest, 2), '^\s\+', '', '')
    endif
    if empty(rest)
        throw 'Codex: prompt is required'
    endif
    let defaults = a:defaults
    " CodexExec supplies this flag only when the user omitted it.
    if empty(defaults) && index(args, '--skip-git-repo-check') < 0
        let defaults = ['--skip-git-repo-check']
    endif
    return ['codex', 'exec', '--color', 'never'] + defaults + args + ['--', rest]
endfunction

function! s:append(run, stream, text) abort
    let buf = a:run.buf
    let text = substitute(a:text, '\r', '', 'g')
    if a:run.output_unloaded || !bufloaded(buf) || empty(text)
        return
    endif
    let last = getbufinfo(buf)[0].linecount
    let followers = filter(win_findbuf(buf), {_, win -> line('.', win) == last})
    let lines = split(text, "\n", 1)
    let unfinished = !empty(lines[-1])
    if !unfinished
        call remove(lines, -1)
    endif
    let pending = get(a:run.pending, a:stream, 0)
    let dim = a:stream ==# 'err' && has('textprop')
    call setbufvar(buf, '&modifiable', 1)
    try
        if pending
            let line = getbufline(buf, pending)[0] . remove(lines, 0)
            call setbufline(buf, pending, line)
            if dim
                call prop_add(pending, 1, {'bufnr': buf, 'type': 'CodexProgress', 'length': strlen(line)})
            endif
        endif
        if !empty(lines)
            call appendbufline(buf, last, lines)
            if a:stream ==# 'err'
                let end = last + len(lines)
                if !empty(a:run.progress) && a:run.progress[-1][1] == last
                    let a:run.progress[-1][1] = end
                else
                    call add(a:run.progress, [last + 1, end])
                endif
            endif
            if dim
                for index in range(len(lines))
                    if !empty(lines[index])
                        call prop_add(last + index + 1, 1,
                                    \ {'bufnr': buf, 'type': 'CodexProgress', 'length': strlen(lines[index])})
                    endif
                endfor
            endif
            let pending = last + len(lines)
        endif
        let a:run.pending[a:stream] = unfinished ? pending : 0
    finally
        call setbufvar(buf, '&modifiable', 0)
    endtry
    for win in followers
        call win_execute(win, 'normal! G')
    endfor
    redraw
endfunction

function! s:output(run, stream, channel, text) abort
    call s:append(a:run, a:stream, a:text)
endfunction

function! s:unload_output(buf) abort
    if !empty(s:run) && s:run.buf == a:buf
        let s:run.output_unloaded = 1
    endif
endfunction

function! s:closed(run, channel) abort
    let a:run.closed = 1
    call s:finish(a:run)
endfunction

function! s:exited(run, job, code) abort
    let a:run.code = a:code
    call s:finish(a:run)
endfunction

function! s:fold_progress() abort
    if empty(get(b:, 'codex_progress_folds', []))
        return
    endif
    setlocal foldmethod=manual foldminlines=0
    for [first, last] in b:codex_progress_folds
        if foldlevel(first) == 0
            execute first . ',' . last . 'fold'
        endif
    endfor
endfunction

function! s:finish(run) abort
    if get(a:run, 'closed', 0) && has_key(a:run, 'code') && !a:run.done
        if a:run.stopped
            call s:append(a:run, 'status', "\n[Stopped]\n")
        elseif a:run.code != 0
            call s:append(a:run, 'status', "\n[Failed (exit " . a:run.code . ")]\n")
        elseif has('folding') && !empty(a:run.progress)
                    \ && !a:run.output_unloaded && bufloaded(a:run.buf)
            call setbufvar(a:run.buf, 'codex_progress_folds', a:run.progress)
            for win in win_findbuf(a:run.buf)
                call win_execute(win, 'call ' . expand('<SID>') . 'fold_progress()')
            endfor
        endif
        let a:run.done = 1
    endif
endfunction

function! s:stop() abort
    if !empty(s:run) && !s:run.done && job_status(s:run.job) ==# 'run'
        if job_stop(s:run.job, 'kill')
            let s:run.stopped = 1
        else
            echoerr 'Codex: failed to stop job'
        endif
    endif
endfunction

function! s:start(text, defaults) abort
    if !empty(s:run) && !s:run.done
        echoerr 'Codex is running. Use :CodexStop first.'
        return
    endif
    try
        let argv = s:argv(a:text, a:defaults)
    catch /^Codex:/
        echoerr v:exception
        return
    endtry
    if !executable(argv[0])
        echoerr 'Codex: codex executable not found in PATH'
        return
    endif
    let cwd = getcwd()
    botright 15new
    setlocal buftype=nofile bufhidden=hide noswapfile nobuflisted
    setlocal nonumber norelativenumber wrap nolist nospell
    setlocal filetype=markdown
    nnoremap <silent><buffer> q <Cmd>close<CR>
    let separate_progress = !empty(a:defaults)
    let run = {'buf': bufnr('%'), 'pending': {}, 'progress': [],
                \ 'output_unloaded': 0, 'stopped': 0, 'done': 0}
    if separate_progress && has('textprop')
        let highlight = hlexists('Comment') ? 'Comment' : 'NonText'
        call prop_type_add('CodexProgress', {'bufnr': run.buf, 'highlight': highlight, 'combine': 0})
    endif
    let s:run = run
    execute 'file ' . fnameescape('[Codex ' . run.buf . ']')
    call setline(1, ['> ' . a:text, ''])
    normal! G
    setlocal nomodifiable
    let options = {
                \ 'cwd': cwd,
                \ 'in_io': 'null',
                \ 'out_mode': 'raw',
                \ 'err_io': 'out',
                \ 'out_cb': function('s:output', [run, 'out']),
                \ 'close_cb': function('s:closed', [run]),
                \ 'exit_cb': function('s:exited', [run]),
                \ 'stoponexit': 'kill',
                \ }
    if separate_progress
        let options.err_io = 'pipe'
        let options.err_mode = 'raw'
        let options.err_cb = function('s:output', [run, 'err'])
    endif
    let run.job = job_start(argv, options)
    if job_status(run.job) ==# 'fail'
        let run.done = 1
        call s:append(run, 'status', "[Failed to start codex]\n")
    endif
endfunction

command! -nargs=+ CodexExec call s:start(<q-args>, [])
command! -nargs=+ Codex call s:start(<q-args>,
            \ ['--ephemeral', '--skip-git-repo-check', '--approve-for-me'])
command! -nargs=0 CodexStop call s:stop()

augroup codex
    autocmd!
    autocmd BufUnload * call s:unload_output(str2nr(expand('<abuf>')))
    autocmd BufWinEnter * call s:fold_progress()
    autocmd VimLeavePre * call s:stop()
augroup END
