package server

import (
	"context"
	"database/sql"
	"log"
	"net/http"

	"github.com/danielgtaylor/huma/v2"
	"github.com/go-chi/chi/v5"
	"github.com/go-chi/chi/v5/middleware"
)

func RunHTTPServer(setupCtx context.Context, db *sql.DB) error {
	router, _ := newRouter(db)

	srv := &http.Server{
		Addr:    ":8080",
		Handler: router,
	}

	log.Printf("Stashing server on http://localhost%s", srv.Addr)

	go func() {
		<-setupCtx.Done()
		srv.Shutdown(context.Background())
	}()
	return srv.ListenAndServe()

}

// newRouter registers every route and its documentation. Handlers only use db
// when a request arrives, so a nil db is fine for generating the spec.
func newRouter(db *sql.DB) (chi.Router, huma.API) {
	router := chi.NewRouter()
	router.Use(
		middleware.Logger,
		middleware.Recoverer,
	)

	docs := newDocs(router)

	setupAuthorsRoutes(router, docs, db)

	return router, docs
}

// OpenAPI returns the API spec without a database or a running server.
func OpenAPI() *huma.OpenAPI {
	_, docs := newRouter(nil)
	return docs.OpenAPI()
}
