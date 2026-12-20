package transport

// Enabled only by the synchronized receive-boundary replay build.
RECV_OBSERVER_ENABLED :: #config(GRAPHQL_TRANSPORT_RECV_OBSERVER, false)

when RECV_OBSERVER_ENABLED {
	Recv_Boundary :: enum { Header, Body }
	// The replay installs this before serving and synchronizes within the callback.
	recv_observer: proc(boundary: Recv_Boundary, got, want: int)
}
