program fortshell
    !! fortshell init --data DIR
    !! fortshell serve --data DIR --web DIR [--listen HOST:PORT]
    use, intrinsic :: iso_fortran_env, only: error_unit, output_unit
    use fortshell_auth, only: auth_init
    use fortshell_server, only: server_open, server_run, server_t
    use fortshell_store, only: store_init
    use fortstd_status, only: status_t
    implicit none

    character(len=:), allocatable :: command, data, web, listen, token
    type(server_t) :: server
    type(status_t) :: status
    integer :: stat, colon, port, i, n
    character(len=4096) :: arg

    data = ''
    web = ''
    listen = '127.0.0.1:4180'
    n = command_argument_count()
    if (n < 1) call usage()
    call get_command_argument(1, arg)
    command = trim(arg)
    i = 2
    do while (i <= n)
        call get_command_argument(i, arg)
        if (i == n) call usage()
        select case (trim(arg))
        case ('--data')
            call get_command_argument(i + 1, arg)
            data = trim(arg)
        case ('--web')
            call get_command_argument(i + 1, arg)
            web = trim(arg)
        case ('--listen')
            call get_command_argument(i + 1, arg)
            listen = trim(arg)
        case default
            call usage()
        end select
        i = i + 2
    end do
    if (len(data) == 0) call usage()

    select case (command)
    case ('init')
        call store_init(data, stat)
        if (stat == 0) call auth_init(data, token, stat)
        if (stat /= 0) call fail('cannot initialise '//data)
        write (output_unit, '(a)') token
    case ('serve')
        if (len(web) == 0) call usage()
        call store_init(data, stat)
        if (stat /= 0) call fail('cannot open '//data)
        colon = index(listen, ':', back=.true.)
        if (colon < 2) call usage()
        read (listen(colon + 1:), *, iostat=stat) port
        if (stat /= 0) call usage()
        call server_open(server, data, web, listen(1:colon - 1), port, status)
        if (.not. status%ok()) call fail('cannot serve on '//listen//': '//status%message)
        call server_run(server, status)
        call fail(status%message)
    case default
        call usage()
    end select

contains

    subroutine usage()
        write (error_unit, '(a)') 'usage: fortshell init --data DIR', &
            '       fortshell serve --data DIR --web DIR [--listen HOST:PORT]'
        stop 2
    end subroutine usage

    subroutine fail(message)
        character(len=*), intent(in) :: message

        write (error_unit, '(a)') 'fortshell: '//message
        stop 1
    end subroutine fail

end program fortshell
