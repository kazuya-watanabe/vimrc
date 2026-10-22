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

function! s:images(text) abort
    let rest = a:text
    let images = []
    let options = ''
    try
        while !empty(rest)
            if rest =~# '^--\%(\s\|$\)'
                return [images, empty(options) ? rest : options]
            endif
            let [word, tail] = s:word(rest)
            let tail = substitute(tail, '^\s\+', '', '')
            if empty(options) && rest =~# '^-'
                let options = rest
            endif
            if empty(options)
                call extend(images, ['--image', word])
            endif
            let rest = tail
        endwhile
    catch /^Codex:/
        " Without a delimiter, this is free-form prompt text.
    endtry
    return [[], a:text]
endfunction

function! s:argv(text) abort
    let rest = trim(a:text)
    let args = []
    let valued = ['-c', '--config', '--enable', '--disable', '-i', '--image',
                \ '-m', '--model', '--local-provider', '-p', '--profile',
                \ '-s', '--sandbox', '-C', '--cd', '--add-dir', '--thread-source',
                \ '--output-schema', '--color', '-o', '--output-last-message']
    while rest =~# '^-'
        let [word, rest] = s:word(rest)
        let rest = substitute(rest, '^\s\+', '', '')
        if word ==# '--'
            break
        endif
        let equals = stridx(word, '=')
        let inline = word =~# '^--' && equals >= 0
                    \ && index(valued, strpart(word, 0, equals)) >= 0
        if inline
            let value = strpart(word, equals + 1)
            let word = strpart(word, 0, equals)
        endif
        call add(args, word)
        if index(valued, word) >= 0
            if !inline
                if empty(rest)
                    throw 'Codex: missing value for ' . word
                endif
                let [value, rest] = s:word(rest)
            endif
            call add(args, value)
            let rest = substitute(rest, '^\s\+', '', '')
            " A delimiter makes the end of a variadic image list unambiguous.
            if index(['-i', '--image'], word) >= 0
                let [images, rest] = s:images(rest)
                call extend(args, images)
            endif
        endif
    endwhile
    if empty(rest)
        throw 'Codex: prompt is required'
    endif
    if index(args, '--skip-git-repo-check') < 0
        call insert(args, '--skip-git-repo-check')
    endif
    return ['codex', 'exec', '--color', 'never'] + args + ['--', rest]
endfunction

function! s:append(run, text) abort
    if !bufexists(a:run.buf)
        return
    endif
    let text = substitute(a:text, '\r\n', "\n", 'g')
    let text = substitute(text, '\r', '', 'g')
    let lines = split(a:run.tail . text, "\n", 1)
    let a:run.tail = lines[-1]
    let last = len(getbufline(a:run.buf, 1, '$'))
    call setbufvar(a:run.buf, '&modifiable', 1)
    call setbufline(a:run.buf, last, lines[0])
    if len(lines) > 1
        call appendbufline(a:run.buf, last, lines[1:])
    endif
    call setbufvar(a:run.buf, '&modifiable', 0)
    for win in win_findbuf(a:run.buf)
        call win_execute(win, 'normal! G')
    endfor
    redraw
endfunction

function! s:output(run, channel, text) abort
    call s:append(a:run, a:text)
endfunction

function! s:closed(run, channel) abort
    let a:run.closed = 1
    call s:finish(a:run)
endfunction

function! s:exited(run, job, code) abort
    let a:run.code = a:code
    call s:finish(a:run)
endfunction

function! s:finish(run) abort
    if get(a:run, 'closed', 0) && has_key(a:run, 'code') && !a:run.done
        call s:append(a:run, "\n\n[" . (a:run.stopped ? 'Stopped' : 'Exit ' . a:run.code) . "]\n")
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

function! s:start(text) abort
    if !empty(s:run) && !s:run.done
        echoerr 'Codex is running. Use :CodexStop first.'
        return
    endif
    try
        let argv = s:argv(a:text)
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
    let run = {'buf': bufnr('%'), 'tail': '', 'stopped': 0, 'done': 0}
    let s:run = run
    execute 'file ' . fnameescape('[Codex ' . run.buf . ']')
    call setline(1, ['> ' . a:text, '', ''])
    setlocal nomodifiable
    let run.job = job_start(argv, {
                \ 'cwd': cwd,
                \ 'in_io': 'null',
                \ 'out_mode': 'raw',
                \ 'err_io': 'out',
                \ 'out_cb': function('s:output', [run]),
                \ 'close_cb': function('s:closed', [run]),
                \ 'exit_cb': function('s:exited', [run]),
                \ 'stoponexit': 'kill',
                \ })
    if job_status(run.job) ==# 'fail'
        let run.done = 1
        call s:append(run, "[Failed to start codex]\n")
    endif
endfunction

command! -nargs=+ Codex call s:start(<q-args>)
command! -nargs=0 CodexStop call s:stop()

augroup codex
    autocmd!
    autocmd VimLeavePre * call s:stop()
augroup END
