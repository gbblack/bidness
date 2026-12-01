package server

import (
	"database/sql"
	"encoding/json"
	"errors"
	"log"
	"net/http"
	"time"

	sqlc "api/datastore/sqlc"

	"github.com/danielgtaylor/huma/v2"
	"github.com/go-chi/chi/v5"
	"github.com/google/uuid"
)

type Author struct {
	ID           uuid.UUID `json:"id" doc:"Author public ID, used in /authors/{id}"`
	Name         string    `json:"name"`
	Bio          *string   `json:"bio" doc:"Null when the author has no bio"`
	WorkCount    int64     `json:"work_count" doc:"Number of active works the author wrote"`
	CreatedAt    time.Time `json:"created_at"`
	LastModified time.Time `json:"last_modified"`
}

func setupAuthorsRoutes(r chi.Router, docs huma.API, db *sql.DB) {
	r.Route("/authors", func(authorsRouter chi.Router) {
		authorsRouter.Get("/{id}", getAuthor(db))
	})

	document(docs, endpoint{
		ID:      "get-author",
		Method:  http.MethodGet,
		Path:    "/authors/{id}",
		Tag:     "Authors",
		Summary: "Author page header",
		Description: "Name, bio and work count for the author page. " +
			"An author is anyone credited as author on the original edition of a work.",
		Params: []param{{
			Name:        "id",
			In:          "path",
			Description: "Author public ID",
			Type:        uuid.UUID{},
		}},
		Response: Author{},
		Errors:   []int{http.StatusBadRequest, http.StatusNotFound, http.StatusInternalServerError},
	})
}

func getAuthor(db *sql.DB) http.HandlerFunc {
	queries := sqlc.New(db)

	return func(w http.ResponseWriter, r *http.Request) {
		id, err := uuid.Parse(chi.URLParam(r, "id"))
		if err != nil {
			http.Error(w, "invalid author id", http.StatusBadRequest)
			return
		}

		row, err := queries.GetAuthor(r.Context(), id)
		if err != nil {
			if errors.Is(err, sql.ErrNoRows) {
				http.Error(w, "author not found", http.StatusNotFound)
				return
			}

			log.Printf("failed to get author: %v", err)
			http.Error(w, "failed to get author", http.StatusInternalServerError)
			return
		}

		a := Author{
			ID:           row.PublicID,
			Name:         row.Name,
			WorkCount:    row.WorkCount,
			CreatedAt:    row.CreatedAt,
			LastModified: row.LastModified,
		}
		if row.Bio.Valid {
			a.Bio = &row.Bio.String
		}

		w.Header().Set("Content-Type", "application/json")

		if err := json.NewEncoder(w).Encode(a); err != nil {
			log.Printf("failed to encode author: %v", err)
			return
		}
	}
}
