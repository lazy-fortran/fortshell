program test_server
    !! `fortshell serve` in a program of its own: sign-in, idempotent numbered
    !! batches, gaps, log reads, change events and writers at the same time.
    use, intrinsic :: iso_fortran_env, only: int64
    use fortshell_auth, only: auth_init
    use fortshell_server, only: server_open, server_run, server_t
    use fortshell_store, only: store_init
    use fortstd_network, only: connection_t, network_close, network_connect, network_receive, network_send
    use fortstd_program, only: job_t, program_arguments, program_close, program_start, program_t
    use fortstd_status, only: status_t
    use fortstd_string, only: str, string_list_t
    use fortstd_system, only: file_read_all, file_write_all, folder_create, folder_create_temporary, &
        folder_remove_tree, program_own, time_sleep
    implicit none

    integer(int64), parameter :: SECOND = 1000000000_int64
    character(len=2), parameter :: CRLF = achar(13)//achar(10)
    character(len=*), parameter :: BYTES = 'Content-Type: application/octet-stream'//CRLF
    character(len=:), allocatable :: root, data, web, token, reply, cookie
    type(connection_t) :: stream, writers(4)
    type(string_list_t) :: arguments
    type(program_t) :: run
    type(status_t) :: status
    type(job_t) :: job
    integer :: port, stat, k, i, writer

    call program_arguments(arguments)
    if (arguments%n > 0) then
        call serve(arguments%items(1)%s)
        stop
    end if

    call folder_create_temporary('fortshell-', root, status)
    data = root//'/data'
    web = root//'/web'
    call folder_create(web, status)
    call file_write_all(web//'/index.html', '<title>FortShell</title>', status)
    call store_init(data, stat)
    call check(stat == 0, 'data directory created')
    call auth_init(data, token, stat)
    call check(stat == 0 .and. len(token) == 64, 'login token issued')

    call program_own(job%program, status)
    call job%arguments%push(root)
    call program_start(run, job, status)
    do i = 1, 1000
        call file_read_all(root//'/port', reply, status)
        if (status%ok()) exit
        call time_sleep(SECOND/100)
    end do
    read (reply, *, iostat=stat) port
    call check(stat == 0, 'server listens')

    reply = request('GET / HTTP/1.1'//CRLF//CRLF)
    call check(index(reply, '<title>FortShell</title>') > 0, 'application served without sign-in')

    reply = request('GET /api/docs HTTP/1.1'//CRLF//CRLF)
    call check(status_is(reply, 401), 'documents need a session')

    reply = request('POST /api/login HTTP/1.1'//CRLF//'Content-Type: text/plain'//CRLF// &
        'Content-Length: 64'//CRLF//CRLF//token)
    call check(status_is(reply, 415), 'login needs the binary content type')
    reply = request('POST /api/login HTTP/1.1'//CRLF//BYTES//'Content-Length: 64'//CRLF//CRLF// &
        repeat('0', 64))
    call check(status_is(reply, 403), 'wrong token refused')
    reply = request('POST /api/login HTTP/1.1'//CRLF//BYTES//'Content-Length: 64'//CRLF//CRLF//token)
    call check(status_is(reply, 200), 'right token signs in')
    k = index(reply, 'Set-Cookie: fortshell_session=')
    call check(k > 0, 'session cookie set')
    call check(index(reply, 'HttpOnly; Secure; SameSite=Strict') > 0, 'cookie is HttpOnly, Secure, Strict')
    cookie = 'Cookie: '//reply(k + 12:k + 12 + len('fortshell_session=') + 63)//CRLF

    reply = append('d1', 'c1', 1, 'abc')
    call check(status_is(reply, 200) .and. index(reply, '{"size":') > 0, 'first batch stored')
    reply = append('d1', 'c1', 1, 'abc')
    call check(status_is(reply, 200), 'repeated batch acknowledged')
    reply = append('d1', 'c1', 3, 'xyz')
    call check(status_is(reply, 409) .and. index(reply, '"gap"') > 0, 'gap reported')
    reply = append('d1', 'c1', 2, 'de')
    call check(status_is(reply, 200), 'next batch stored')

    reply = request('GET /api/docs/d1?from=0 HTTP/1.1'//CRLF//cookie//CRLF)
    call check(status_is(reply, 200), 'log read')
    call check(count_of(reply, 'c1 1 3'//achar(10)//'abc'//achar(10)) == 1, 'repeated batch stored once')
    call check(index(reply, 'c1 2 2'//achar(10)//'de'//achar(10)) > 0, 'second batch in order')
    call check(index(reply, 'xyz') == 0, 'batch after a gap not stored')
    call check(index(reply, 'X-Log-Size: 21') > 0, 'log size header')
    reply = request('GET /api/docs/d1?from=11 HTTP/1.1'//CRLF//cookie//CRLF)
    call check(index(reply, CRLF//CRLF//'c1 2 2') > 0, 'read from an offset')
    reply = request('GET /api/docs/d1?from=99 HTTP/1.1'//CRLF//cookie//CRLF)
    call check(status_is(reply, 416), 'offset beyond the log refused')
    reply = request('GET /api/docs/..%2fx HTTP/1.1'//CRLF//cookie//CRLF)
    call check(status_is(reply, 404), 'invalid document id refused')

    reply = request('GET /api/docs HTTP/1.1'//CRLF//cookie//CRLF)
    call check(index(reply, '"d1":21') > 0, 'document listed with its size')

    ! The event stream announces the current state, then each growth.
    call network_connect(stream, '127.0.0.1', port, status, 5*SECOND)
    call network_send(stream, 'GET /api/events HTTP/1.1'//CRLF//cookie//CRLF, status)
    reply = read_until(stream, '"size":21}')
    call check(index(reply, 'event: doc') > 0, 'initial event')
    reply = append('d1', 'c2', 1, 'f')
    reply = read_until(stream, '"size":30}')
    call check(index(reply, '"id":"d1","size":30}') > 0, 'event after an append')
    call network_close(stream, status)

    ! Writers at the same time keep every record whole.
    do i = 1, 25
        do writer = 1, 4
            call network_connect(writers(writer), '127.0.0.1', port, status, 5*SECOND)
            call network_send(writers(writer), closing(batch_request('d2', 'w'//str(writer), i, &
                repeat(achar(96 + writer), 100))), status)
        end do
        do writer = 1, 4
            reply = rest_of(writers(writer))
            call check(status_is(reply, 200), 'every batch acknowledged')
        end do
    end do
    reply = request('GET /api/docs/d2?from=0 HTTP/1.1'//CRLF//cookie//CRLF)
    do writer = 1, 4
        call check(count_of(reply, repeat(achar(96 + writer), 100)//achar(10)) == 25, &
            'concurrent records intact')
    end do

    reply = request('DELETE /api/session HTTP/1.1'//CRLF//cookie//CRLF)
    call check(index(reply, 'Max-Age=0') > 0, 'sign-out clears the cookie')
    reply = request('GET /api/docs HTTP/1.1'//CRLF//cookie//CRLF)
    call check(status_is(reply, 401), 'session ends with sign-out')

    call program_close(run, status)
    call folder_remove_tree(root, status)

contains

    subroutine serve(root)
        character(len=*), intent(in) :: root
        type(server_t) :: server
        type(status_t) :: status

        call server_open(server, root//'/data', root//'/web', '127.0.0.1', 0, status)
        if (.not. status%ok()) error stop 'cannot serve'
        call file_write_all(root//'/port', str(server%web%port), status)
        call server_run(server, status)
        error stop 'server ended'
    end subroutine serve

    function append(doc, client, seq, batch) result(reply)
        character(len=*), intent(in) :: doc, client, batch
        integer, intent(in) :: seq
        character(len=:), allocatable :: reply

        reply = request(batch_request(doc, client, seq, batch))
    end function append

    function batch_request(doc, client, seq, batch) result(text)
        character(len=*), intent(in) :: doc, client, batch
        integer, intent(in) :: seq
        character(len=:), allocatable :: text

        text = 'POST /api/docs/'//doc//'?client='//client//'&seq='//str(seq)//' HTTP/1.1'//CRLF// &
            cookie//BYTES//'Content-Length: '//str(len(batch))//CRLF//CRLF//batch
    end function batch_request

    logical function status_is(reply, code)
        character(len=*), intent(in) :: reply
        integer, intent(in) :: code
        character(len=16) :: c

        write (c, '(i0)') code
        status_is = index(reply, 'HTTP/1.1 '//trim(c)//' ') == 1
    end function status_is

    integer function count_of(text, part) result(n)
        character(len=*), intent(in) :: text, part
        integer :: k, at

        n = 0
        at = 1
        do
            k = index(text(at:), part)
            if (k == 0) exit
            n = n + 1
            at = at + k + len(part) - 1
        end do
    end function count_of

    function request(text) result(reply)
        character(len=*), intent(in) :: text
        character(len=:), allocatable :: reply
        type(connection_t) :: connection

        call network_connect(connection, '127.0.0.1', port, status, 5*SECOND)
        call network_send(connection, closing(text), status)
        reply = rest_of(connection)
    end function request

    function closing(text) result(whole)
        !! The request, with the wish that the server closes after the answer.
        character(len=*), intent(in) :: text
        character(len=:), allocatable :: whole
        integer :: head

        head = index(text, CRLF) + 1
        whole = text(:head)//'Connection: close'//CRLF//text(head + 1:)
    end function closing

    function rest_of(connection) result(reply)
        type(connection_t), intent(inout) :: connection
        character(len=:), allocatable :: reply, part

        reply = ''
        do
            call network_receive(connection, part, status, 5*SECOND)
            if (.not. status%ok() .or. len(part) == 0) exit
            reply = reply//part
        end do
        call network_close(connection, status)
    end function rest_of

    function read_until(connection, marker) result(got)
        type(connection_t), intent(in) :: connection
        character(len=*), intent(in) :: marker
        character(len=:), allocatable :: got, part

        got = ''
        do while (index(got, marker) == 0)
            call network_receive(connection, part, status, 5*SECOND)
            if (.not. status%ok() .or. len(part) == 0) exit
            got = got//part
        end do
    end function read_until

    subroutine check(ok, what)
        logical, intent(in) :: ok
        character(len=*), intent(in) :: what

        if (.not. ok) then
            write (*, '(a)') 'FAIL: '//what
            if (allocated(reply)) write (*, '(a)') reply(1:min(len(reply), 600))
            call program_close(run, status)
            call folder_remove_tree(root, status)
            error stop 1
        end if
    end subroutine check

end program test_server
