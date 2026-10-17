/**
 * Types et helpers du tableau de bord personnalisable.
 *
 * Le layout est persisté en base (table `dashboards`, ligne « main ») via
 * /dashboards/default. Un layout vide renvoie DEFAULT_LAYOUT côté API : la vue
 * d'ensemble reste identique tant qu'on n'entre pas en édition.
 */

export interface Tile {
  id: string
  type: 'stat' | 'hass-entity' | 'hosts-group' | 'events' | 'host'
  title?: string
  /** Largeur en colonnes de la grille 4 colonnes (1 à 4). */
  w?: number
  /** type=stat : hosts | cpu | ram | containers | services | updates | health */
  metric?: string
  /** type=hass-entity / host : hôte source */
  host_id?: number
  entity_id?: string
}

export const STAT_LABEL: Record<string, string> = {
  hosts: 'Hôtes',
  cpu: 'CPU moyen',
  ram: 'RAM moyenne',
  containers: 'Conteneurs',
  services: 'Services web',
  updates: 'Mises à jour',
  health: 'Santé',
}

export const TILE_TYPE_LABEL: Record<Tile['type'], string> = {
  stat: 'Statistique',
  'hass-entity': 'Capteur Home Assistant',
  'hosts-group': 'Groupe d\'hôtes',
  events: 'Journal d\'activité',
  host: 'Hôte individuel',
}

/** Layout par défaut : reproduit la vue d'ensemble historique. */
export const DEFAULT_LAYOUT: Tile[] = [
  { id: 'stat-hosts', type: 'stat', metric: 'hosts' },
  { id: 'stat-cpu', type: 'stat', metric: 'cpu' },
  { id: 'stat-ram', type: 'stat', metric: 'ram' },
  { id: 'stat-containers', type: 'stat', metric: 'containers' },
  { id: 'stat-services', type: 'stat', metric: 'services' },
  { id: 'stat-updates', type: 'stat', metric: 'updates' },
  { id: 'hosts-all', type: 'hosts-group', w: 2 },
  { id: 'events', type: 'events', w: 2 },
]
