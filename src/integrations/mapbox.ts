import { z } from 'zod';
import { ServiceUnavailableError } from '../core/errors.js';
import type { GeocodingAdapter, GeoPoint } from './contracts.js';

const features = z.object({
  attribution: z.string(),
  features: z.array(z.object({
    geometry: z.object({ coordinates: z.tuple([z.number().min(-180).max(180), z.number().min(-90).max(90)]) }),
    properties: z.object({ name: z.string(), full_address: z.string().optional(), place_formatted: z.string().optional(),
      feature_type: z.string(), coordinates: z.object({ accuracy: z.string().optional() }).optional() }),
  })),
});
const routes = z.object({
  code: z.enum(['Ok','NoRoute','NoSegment']),
  routes: z.array(z.object({ distance: z.number().nonnegative(), duration: z.number().nonnegative() })).optional(),
});

export class MapboxGeocodingAdapter implements GeocodingAdapter {
  readonly providerName = 'mapbox';

  constructor(private readonly token: string) {}

  private async request<T>(path: string, query: Record<string, string>, schema: z.ZodType<T>): Promise<T> {
    const url = new URL(path, 'https://api.mapbox.com');
    url.search = new URLSearchParams({ ...query, access_token: this.token }).toString();
    try {
      const response = await fetch(url, { signal: AbortSignal.timeout(4500), redirect: 'error' });
      if (!response.ok) throw new Error('Provider rejected the request');
      return schema.parse(await response.json());
    } catch {
      // Provider errors may contain a URL with credentials or a customer's address.
      throw new ServiceUnavailableError('The location provider is temporarily unavailable.');
    }
  }

  private async search(path: 'forward' | 'reverse', query: Record<string, string>) {
    const data = await this.request('/search/geocode/v6/'+path, { ...query, country:'IN', permanent:'false' }, features);
    return {
      attribution: data.attribution,
      items: data.features.map(({geometry,properties}) => ({
        lng: geometry.coordinates[0],lat: geometry.coordinates[1],
        label: properties.full_address ?? [properties.name,properties.place_formatted].filter(Boolean).join(', '),
        precision: properties.coordinates?.accuracy ?? properties.feature_type,
      })),
    };
  }

  geocode(address: string) {
    return this.search('forward', { q:address,autocomplete:'false',limit:'5' });
  }

  autocomplete(query: string) {
    return this.search('forward', { q:query,autocomplete:'true',limit:'5' });
  }

  reverse(point: GeoPoint) {
    return this.search('reverse', { latitude:String(point.lat),longitude:String(point.lng) });
  }

  async roadRoute(origin: GeoPoint, destination: GeoPoint) {
    const waypoints = `${origin.lng},${origin.lat};${destination.lng},${destination.lat}`;
    const data = await this.request('/directions/v5/mapbox/driving/'+waypoints, { overview:'false' }, routes);
    const route = data.routes?.[0];
    if (data.code==='Ok' && !route) throw new ServiceUnavailableError('The location provider returned an incomplete route.');
    return route ? { roadDistanceMeters:Math.round(route.distance),estimatedTravelSeconds:Math.round(route.duration) } : null;
  }
}
