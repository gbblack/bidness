package api

import (
	"api/datastore"
	"api/server"
	"context"
	"log"
)

func Main() {
	ctx, cancel := context.WithCancel(context.Background())
	defer cancel()

	db, err := datastore.SetupDB(ctx, "./datastore", false)
	if err != nil {
		log.Fatal(err)
	}
	defer db.Close()

	if err := server.RunHTTPServer(ctx, db.DB); err != nil {
		log.Fatal(err)
	}
}
