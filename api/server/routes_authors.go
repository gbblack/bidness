package server

import (
	"database/sql"
	"encoding/json"
	"errors"
	"log"
	"net/http"
	"time"

	sqlc "api/datastore/sqlc"

	"github.com/go-chi/chi/v5"
	"github.com/google/uuid"
)

type Author struct {
	ID           uuid.UUID `json:"id"`
	Name         string    `json:"name"`
	Bio          *string   `json:"bio"`
	WorkCount    int64     `json:"work_count"`
	CreatedAt    time.Time `json:"created_at"`
	LastModified time.Time `json:"last_modified"`
}

type AuthorData struct {
	Key     string `json:"key"`
	Name    string `json:"name"`
	TypeKey string `json:"type_key"`
}

func setupAuthorsRoutes(r chi.Router, db *sql.DB) {
	r.Route("/authors", func(authorsRouter chi.Router) {
		authorsRouter.Get("/{id}", getAuthor(db))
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
