Rails.application.routes.draw do
  # Define your application routes per the DSL in https://guides.rubyonrails.org/routing.html

  # Reveal health status on /up that returns 200 if the app boots with no exceptions, otherwise 500.
  # Can be used by load balancers and uptime monitors to verify that the app is live.
  get "up" => "rails/health#show", :as => :rails_health_check

  # Render dynamic PWA files from app/views/pwa/*
  get "service-worker" => "rails/pwa#service_worker", :as => :pwa_service_worker
  get "manifest" => "rails/pwa#manifest", :as => :pwa_manifest

  # Defines the root path route ("/")
  # root "posts#index"

  get "test/worker_process" => "worker_process#show"
  get "test/bodyless_request" => "worker_process#show"
  get "test/rate_limit" => "rate_limit#show"
  get "test/outbound_connection" => "outbound_connection#show"
  get "test/path_traversal" => "path_traversal#show"
  get "test/httpx" => "httpx#show"

  # Enable custom 404 page for test/e2e/attack_wave_test.rb.
  get "/404" => "errors#not_found"
end
