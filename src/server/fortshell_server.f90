module fortshell_server
    !! `fortshell serve`: the web application as static files and the document
    !! API below /api, which needs a session.
    use, intrinsic :: iso_fortran_env, only: int64, error_unit
    use fortshell_auth, only: auth_check, auth_login, auth_logout, SESSION_COOKIE
    use fortshell_store, only: STORE_GAP, STORE_OK, store_append, store_changes_dir, &
        store_documents, store_list, store_read, store_size, valid_id
    use fortstd_status, only: status_t
    use fortstd_string, only: str, string_list_t
    use fortweb_files, only: file_answer
    use fortweb_message, only: http_message_t
    use fortweb_server, only: web_answer, web_event_t, web_open, web_server_t, web_stream, web_tell, &
        web_wait, web_watch, WEB_CHANGED, WEB_REQUEST
    use fortweb_url, only: target_path, target_value
    implicit none
    private

    public :: server_open, server_run

    character(len=*), parameter :: JSON = 'application/json', BYTES = 'application/octet-stream'
    integer, parameter :: CHANGES = 0

    type, public :: server_t
        type(web_server_t) :: web
        character(len=:), allocatable, private :: data, site
        type(string_list_t), private :: told            ! documents that all streams know
        integer(int64), allocatable, private :: sizes(:)    ! and the sizes they were told
    end type server_t

contains

    subroutine server_open(server, data, site, address, port, status)
        !! `data` is the folder of the documents and `site` that of the web
        !! application. Port 0 stands for a free one, then in `server%web%port`.
        type(server_t), intent(out) :: server
        character(len=*), intent(in) :: data, site, address
        integer, intent(in) :: port
        type(status_t), intent(out) :: status

        server%data = data
        server%site = site
        allocate (server%sizes(0))
        call web_open(server%web, status, port, address)
        if (status%ok()) call web_watch(server%web, store_changes_dir(data), CHANGES, status)
    end subroutine server_open

    subroutine server_run(server, status)
        !! Returns only after an error.
        type(server_t), intent(inout) :: server
        type(status_t), intent(out) :: status
        type(web_event_t) :: event

        do
            call web_wait(server%web, event, status)
            if (.not. status%ok()) return
            if (event%kind == WEB_CHANGED) call announce(server)
            if (event%kind == WEB_REQUEST) call respond(server, event%guest, event%request)
        end do
    end subroutine server_run

    subroutine respond(server, guest, request)
        type(server_t), intent(inout) :: server
        integer, intent(in) :: guest
        type(http_message_t), intent(in) :: request
        type(http_message_t) :: answer
        character(len=:), allocatable :: path, session

        path = target_path(request%target)
        if (index(path, '/api/') /= 1) then
            call file_answer(request, server%site, answer)
        else if (path == '/api/login' .and. request%method == 'POST') then
            call login(server, request, answer)
        else
            session = cookie_of(request, SESSION_COOKIE)
            if (.not. auth_check(server%data, session)) then
                call reply(answer, 401, '{"error":"sign in"}')
            else if (path == '/api/session') then
                if (request%method == 'DELETE') then
                    call auth_logout(server%data, session)
                    call reply(answer, 200, '{"signed_in":false}')
                    call answer%set('Set-Cookie', SESSION_COOKIE// &
                        '=; Path=/; Max-Age=0; HttpOnly; Secure; SameSite=Strict')
                else
                    call reply(answer, 200, '{"signed_in":true}')
                end if
            else if (path == '/api/docs' .and. request%method == 'GET') then
                call reply(answer, 200, store_list(server%data))
            else if (path == '/api/events' .and. request%method == 'GET') then
                call web_stream(server%web, guest)
                call announce(server, guest)
                return
            else if (index(path, '/api/docs/') == 1) then
                call document(server, request, path(len('/api/docs/') + 1:), answer)
            else
                call reply(answer, 404, '{"error":"not found"}')
            end if
        end if
        call web_answer(server%web, guest, answer)
    end subroutine respond

    subroutine reply(answer, code, body, kind)
        type(http_message_t), intent(inout) :: answer
        integer, intent(in) :: code
        character(len=*), intent(in) :: body
        character(len=*), intent(in), optional :: kind

        answer%status = code
        answer%body = body
        if (present(kind)) then
            call answer%set('Content-Type', kind)
        else
            call answer%set('Content-Type', JSON)
        end if
    end subroutine reply

    subroutine login(server, request, answer)
        !! The body is the login token. The required content type cannot be
        !! sent cross-site without a preflight, which this server never grants.
        type(server_t), intent(in) :: server
        type(http_message_t), intent(in) :: request
        type(http_message_t), intent(inout) :: answer
        character(len=:), allocatable :: session
        logical :: ok

        if (request%header('content-type') /= BYTES) then
            call reply(answer, 415, '{"error":"content type"}')
            return
        end if
        call auth_login(server%data, trim(request%body), session, ok)
        if (.not. ok) then
            call reply(answer, 403, '{"error":"wrong token"}')
            return
        end if
        call reply(answer, 200, '{"signed_in":true}')
        call answer%set('Set-Cookie', SESSION_COOKIE//'='//session// &
            '; Path=/; Max-Age=31536000; HttpOnly; Secure; SameSite=Strict')
    end subroutine login

    subroutine document(server, request, id, answer)
        !! GET returns the log from byte `from`; POST appends batch `seq` of
        !! `client` and answers with the log size once the batch is on disk.
        type(server_t), intent(in) :: server
        type(http_message_t), intent(in) :: request
        character(len=*), intent(in) :: id
        type(http_message_t), intent(inout) :: answer
        character(len=:), allocatable :: tail, client, text
        integer(int64) :: from, size
        integer :: status, seq, ios

        if (.not. valid_id(id)) then
            call reply(answer, 404, '{"error":"not found"}')
            return
        end if
        select case (request%method)
        case ('GET')
            text = target_value(request%target, 'from')
            read (text, *, iostat=ios) from
            if (ios /= 0) from = 0
            call store_read(server%data, id, from, tail, status)
            if (status /= 0) then
                call reply(answer, 416, '{"error":"range"}')
            else
                call reply(answer, 200, tail, BYTES)
                call answer%set('X-Log-Size', str(from + len(tail, int64)))
            end if
        case ('POST')
            client = target_value(request%target, 'client')
            text = target_value(request%target, 'seq')
            read (text, *, iostat=ios) seq
            if (ios /= 0) seq = 0
            if (.not. valid_id(client) .or. seq < 1) then
                call reply(answer, 400, '{"error":"client and seq"}')
                return
            end if
            if (request%header('content-type') /= BYTES) then
                call reply(answer, 415, '{"error":"content type"}')
                return
            end if
            call store_append(server%data, id, client, seq, request%body, size, status)
            if (status == STORE_OK) then
                call reply(answer, 200, '{"size":'//str(size)//'}')
            else if (status == STORE_GAP) then
                call reply(answer, 409, '{"error":"gap","size":'//str(size)//'}')
            else
                write (error_unit, '(a)') 'fortshell: cannot store a batch of '//id
                call reply(answer, 503, '{"error":"storage"}')
            end if
        case default
            call reply(answer, 405, '{"error":"method"}')
        end select
    end subroutine document

    subroutine announce(server, guest)
        !! Each document whose log grew as {"id":..,"size":..} to all streams,
        !! or every document to the new stream `guest`.
        type(server_t), intent(inout) :: server
        integer, intent(in), optional :: guest
        type(string_list_t) :: ids
        character(len=:), allocatable :: text
        integer(int64) :: now
        integer :: i, k

        call store_documents(server%data, ids)
        do i = 1, ids%n
            now = store_size(server%data, ids%items(i)%s)
            text = '{"id":"'//ids%items(i)%s//'","size":'//str(now)//'}'
            if (present(guest)) then
                call web_tell(server%web, text, name='doc', guest=guest)
                cycle
            end if
            do k = 1, server%told%n
                if (server%told%items(k)%s == ids%items(i)%s) exit
            end do
            if (k > server%told%n) then
                call server%told%push(ids%items(i)%s)
                server%sizes = [server%sizes, -1_int64]
            end if
            if (server%sizes(k) == now) cycle
            server%sizes(k) = now
            call web_tell(server%web, text, name='doc')
        end do
    end subroutine announce

    function cookie_of(request, name) result(value)
        !! Empty if there is none.
        type(http_message_t), intent(in) :: request
        character(len=*), intent(in) :: name
        character(len=:), allocatable :: value
        character(len=:), allocatable :: all
        integer :: first, last, equals

        value = ''
        all = request%header('cookie')
        first = 1
        do while (first <= len(all))
            last = first + index(all(first:), ';') - 2
            if (last < first - 1) last = len(all)
            equals = first - 1 + index(all(first:last), '=')
            if (equals >= first) then
                if (adjustl(all(first:equals - 1)) == name) then
                    value = trim(all(equals + 1:last))
                    return
                end if
            end if
            first = last + 2
        end do
    end function cookie_of

end module fortshell_server
